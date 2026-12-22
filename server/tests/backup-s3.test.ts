import { createHash, randomBytes } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import Database from "better-sqlite3";
import { eq } from "drizzle-orm";
import { drizzle } from "drizzle-orm/better-sqlite3";
import { migrate } from "drizzle-orm/better-sqlite3/migrator";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { HttpError } from "@/lib/api/http";
import type { Db } from "@/lib/db";
import * as schema from "@/lib/db/schema";
import { backupObjects, backupState, familyMembers, familyPeople, kbFilesState, kbNodes, kbVersions, recipes } from "@/lib/db/schema";
import { addPerson } from "@/lib/families/people";
import { bumpNodes } from "@/lib/knowledge/files/changes";
import { rootOf } from "@/lib/knowledge/files/tree";
import { checkFilesState } from "@/lib/knowledge/files/watermark";
import { backupDatabase } from "@/lib/maintenance/backup";
import { S3BackupRunner } from "@/lib/maintenance/s3/backup";
import { S3Client, S3Error } from "@/lib/maintenance/s3/client";
import type { BackupS3Config } from "@/lib/maintenance/s3/config";
import { BackupProblem, type Problem, logMessage, problemText, publicProblem } from "@/lib/maintenance/s3/problem";
import { restoreBackup, type RestoreOptions } from "@/lib/maintenance/s3/restore";
import { applyMigrations } from "@/lib/test/db";
import { makeFamily, makeUser } from "@/lib/test/factories";
import { FakeS3, S3_CONFIG, s3Error } from "@/lib/test/s3";

// Real databases, copied many times: slow on a busy machine.
vi.setConfig({ testTimeout: 60_000 });

const DAY = 24 * 60 * 60_000;
const START = new Date("2026-11-01T04:00:00Z");
const ENCRYPTED: BackupS3Config = { ...S3_CONFIG, encryptionKey: randomBytes(32) };

let dir: string;
let media: string;
let backups: string;
let sqlite: Database.Database;
let db: Db;
let s3: FakeS3;
let now: Date;
let logs: string[];
let mediaBefore: string | undefined;

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "ohana-s3-"));
  media = join(dir, "media");
  backups = join(dir, "backups");
  mediaBefore = process.env.MEDIA_ROOT;
  process.env.MEDIA_ROOT = media;
  sqlite = new Database(join(dir, "live.db"));
  sqlite.pragma("journal_mode = WAL");
  sqlite.pragma("foreign_keys = ON");
  db = drizzle(sqlite, { schema });
  migrate(db, { migrationsFolder: "./drizzle" });
  s3 = new FakeS3();
  s3.now = () => now;
  now = START;
  logs = [];
  family = null;
});

afterEach(() => {
  sqlite.close();
  if (mediaBefore === undefined) delete process.env.MEDIA_ROOT;
  else process.env.MEDIA_ROOT = mediaBefore;
  rmSync(dir, { recursive: true, force: true });
});

function put(path: string, bytes: Buffer | string): void {
  mkdirSync(dirname(join(media, path)), { recursive: true });
  writeFileSync(join(media, path), bytes);
}
const remove = (path: string) => rmSync(join(media, path));
/** A document's contents; its path. */
function blob(bytes: Buffer, family = "family-aaaa"): string {
  const hash = createHash("sha256").update(bytes).digest("hex");
  const path = `files/${family}/${hash.slice(0, 2)}/${hash}`;
  put(path, bytes);
  return path;
}
let family: string | null = null;
/** A document of the family: a file the database knows, with its contents on the disk; its path. */
function document(bytes: Buffer | string, name = "a.pdf"): string {
  family ??= makeFamily(db, makeUser(db).id).id;
  const path = blob(Buffer.from(bytes), family);
  addNode(path, name, Buffer.byteLength(bytes));
  return path;
}
function addNode(path: string, name: string, size: number): void {
  const [, familyId] = path.split("/");
  const root = rootOf(db, familyId);
  bumpNodes(db, familyId, [root.id], now);
  db.insert(kbNodes).values({
    id: name, familyId, parentId: root.id, kind: "file", name, nameKey: name, hash: path.slice(-64), size, change: 1, createdAt: now, updatedAt: now,
  }).run();
}
const nightly = (keep = 14) => backupDatabase(sqlite, backups, now, keep);
const later = (ms: number) => (now = new Date(now.getTime() + ms));
const client = () => ({ fetch: s3.fetch, sleep: async () => undefined, partBytes: 1000 });
const runner = (config: BackupS3Config | null = S3_CONFIG, keep = 14) =>
  new S3BackupRunner(db, { backupDir: backups, keep, config: () => config, client: client(), now: () => now, log: (m) => logs.push(m) });
/** One tick and its run, to the end. */
async function tick(r: S3BackupRunner): Promise<boolean> {
  const started = r.tick(now);
  await r.idle();
  return started;
}
const state = () => db.select().from(backupState).get();
/** A database copy's key (a file's path may hold "/db/" too: a hash starting with "db"). */
const isCopy = (key: string) => key.startsWith("ohana/db/");
/** What members get to see: the code for the app, the sentence for older ones. */
const told = () => {
  const { error, problem } = state()!;
  return { error, problem: problem && JSON.parse(problem) };
};
const row = (path: string) => db.select().from(backupObjects).all().find((r) => r.path === path);
const restore = (opts: Partial<RestoreOptions> = {}, config = S3_CONFIG) =>
  restoreBackup({
    config, client: new S3Client(config, client()), databaseFile: join(dir, "restored", "ohana.db"),
    mediaRoot: join(dir, "restored", "media"), log: (m) => logs.push(m), ...opts,
  });
const restored = (path: string) => readFileSync(join(dir, "restored", "media", path));

describe("a run", () => {
  it("uploads the files, then the newest database copy, and later only what is new", async () => {
    put("recipes/1_1.webp", "soup");
    put("members/f/a.webp", "face");
    const doc = blob(randomBytes(2500)); // in three parts
    put("knowledge/f/scan.jpg", "temporary");
    put("assistant/f/c/1.jpg", "temporary");
    put("variants/200/recipes/1_1.webp", "small soup");
    put("files/family-aaaa/.tmp/x.part", "unfinished");
    put("files/family-aaaa/ab/notes.txt", "not a document");
    await nightly();
    const r = runner();
    expect(await tick(r)).toBe(true);
    expect(s3.keys()).toEqual(["db/ohana-2026-11-01.db", "media/members/f/a.webp", "media/recipes/1_1.webp", `media/${doc}`].sort());
    const puts = s3.requests.filter((q) => q.method !== "GET").map((q) => q.key);
    expect(puts.findIndex(isCopy)).toBeGreaterThan(puts.findLastIndex((k) => k.includes("/media/")));
    expect(state()).toMatchObject({ lastAt: now, lastDatabase: "ohana-2026-11-01.db", pending: 0, error: null, problem: null });
    expect(row(doc)).toMatchObject({ size: 2500, uploadedAt: now, goneSince: null });

    // Nothing new: not a single request, nothing written.
    s3.forget();
    const before = state();
    later(60_000);
    await tick(r);
    expect(s3.count()).toBe(0);
    expect(state()).toEqual(before);

    later(60_000);
    put("recipes/2_1.webp", "cake");
    put("recipes/1_1.webp", "better soup");
    await tick(r);
    expect(s3.requests.map((q) => q.key).sort()).toEqual(["ohana/media/recipes/1_1.webp", "ohana/media/recipes/2_1.webp"]);
    expect(s3.objects.get("ohana/media/recipes/1_1.webp")!.toString()).toBe("better soup");
    expect(state()!.lastAt).toEqual(now);

    // An hour on, the time says the backup is still looked after.
    later(60 * 60_000);
    await tick(r);
    expect(state()!.lastAt).toEqual(now);
  });

  it("is none while nothing is set up, and says what is missing of half a setup", async () => {
    put("recipes/1.webp", "x");
    expect(await tick(runner(null))).toBe(false);
    expect(state()).toBeUndefined();
    const half = new S3BackupRunner(db, {
      backupDir: backups, keep: 14, now: () => now, log: (m) => logs.push(m),
      config: () => {
        throw new Error("The backup isn't set up completely: BACKUP_S3_BUCKET missing");
      },
    });
    expect(await tick(half)).toBe(false);
    expect(state()!.lastAt).toBeNull();
    expect(told()).toEqual({ error: "The backup isn't set up correctly: the server's log says why", problem: { code: "not_set_up" } });
    expect(logs.join("\n")).toContain("BACKUP_S3_BUCKET missing");
  });

  it("runs one at a time and ends when the worker stops, to go on later", async () => {
    put("recipes/1.webp", "x");
    put("recipes/2.webp", "x");
    const r = runner();
    let open: () => void = () => {};
    const gate = new Promise<void>((resolve) => (open = resolve));
    let puts = 0;
    const slow = (async (url: string, init: RequestInit) => {
      if (init.method === "PUT" && ++puts === 2) {
        await Promise.race([gate, new Promise((_, reject) => init.signal!.addEventListener("abort", () => reject(init.signal!.reason)))]);
      }
      return s3.fetch(url, init);
    }) as typeof fetch;
    const s = new S3BackupRunner(db, { backupDir: backups, keep: 14, config: () => S3_CONFIG, client: { ...client(), fetch: slow }, now: () => now, log: () => {} });
    expect(s.tick(now)).toBe(true);
    expect(s.tick(now)).toBe(false);
    while (puts < 2) await new Promise((resolve) => setTimeout(resolve, 1));
    await s.stop(1000);
    open();
    expect(s.tick(now)).toBe(false);
    expect(state()).toMatchObject({ error: null, pending: 1 });
    expect(s3.keys()).toHaveLength(1);
    s3.forget();
    await tick(r);
    expect(s3.count("PUT")).toBe(1);
    expect(s3.keys()).toHaveLength(2);
  });
});

describe("failures", () => {
  it("are recorded, keep the database copy back and are tried again with growing waits", async () => {
    put("recipes/1.webp", "a");
    put("recipes/2.webp", "b");
    await nightly();
    const r = runner();
    s3.intercept = (q) => (q.key.endsWith("/2.webp") ? s3Error(403, "AccessDenied", "Not yours") : undefined);
    await tick(r);
    expect(s3.keys().filter((k) => k.startsWith("db/"))).toEqual([]);
    expect(state()).toMatchObject({ error: "The backup storage refused it (403)", problem: '{"code":"refused","status":403}', lastAt: null, lastDatabase: null });
    expect(state()!.pending).toBeGreaterThanOrEqual(2); // the file and the copy
    expect(logs.join("\n")).toContain("The storage refused PUT: 403 AccessDenied: Not yours");
    expect(logs.join("\n")).not.toContain(S3_CONFIG.secretAccessKey);

    later(59_000);
    expect(await tick(r)).toBe(false);
    later(2000);
    expect(await tick(r)).toBe(true);
    later(4 * 60_000);
    expect(await tick(r)).toBe(false);
    later(2 * 60_000);
    s3.intercept = () => undefined;
    expect(await tick(r)).toBe(true);
    expect(state()).toMatchObject({ error: null, problem: null, pending: 0, lastAt: now, lastDatabase: "ohana-2026-11-01.db" });
    later(60_000);
    expect(await tick(r)).toBe(true); // no wait any more
  });

  it("of a single file don't hold up the rest", async () => {
    const doc = blob(randomBytes(2500));
    put(doc, randomBytes(2500)); // not its contents any more
    put("recipes/1.webp", "a");
    await nightly();
    await tick(runner());
    expect(s3.keys()).toEqual(["db/ohana-2026-11-01.db", "media/recipes/1.webp"]);
    expect(s3.uploads.size).toBe(0);
    expect(state()).toMatchObject({ lastAt: null, pending: 1, lastDatabase: "ohana-2026-11-01.db" });
    expect(told()).toEqual({ error: "1 file couldn't be backed up", problem: { code: "unreadable", files: 1 } });
    expect(logs.join("\n")).toContain(`${doc}: The contents don't have their SHA-256: the file is damaged`);
  });

  it("notice a media folder that isn't mounted, without counting anything as gone", async () => {
    put("recipes/1.webp", "a");
    const r = runner();
    await tick(r);
    renameSync(media, `${media}-away`);
    for (const there of [false, true]) {
      if (there) mkdirSync(media); // the empty mount point
      later(DAY);
      await tick(r);
      expect(told()).toEqual({ error: "The media folder is empty: is its disk mounted?", problem: { code: "media_empty" } });
      expect(row("recipes/1.webp")!.goneSince).toBeNull();
    }
    rmSync(media, { recursive: true });
    renameSync(`${media}-away`, media);
    later(DAY);
    await tick(r);
    expect(state()!.error).toBeNull();
    // The last photo really deleted is no error: the folder is the one that was backed up.
    remove("recipes/1.webp");
    later(60_000);
    await tick(r);
    expect(state()!.error).toBeNull();
    expect(row("recipes/1.webp")!.goneSince).toEqual(now);
  });
});

describe("what is gone", () => {
  it("leaves the bucket after 30 days, unless it came back", async () => {
    put("recipes/1.webp", "a");
    put("recipes/2.webp", "b");
    put("recipes/3.webp", "c");
    const r = runner();
    await tick(r);
    remove("recipes/1.webp");
    remove("recipes/2.webp");
    later(60_000);
    await tick(r);
    const gone = now;
    expect(row("recipes/1.webp")!.goneSince).toEqual(gone);
    later(10 * DAY);
    put("recipes/2.webp", "b");
    await tick(r);
    expect(row("recipes/2.webp")!.goneSince).toBeNull();
    later(19 * DAY);
    await tick(r);
    expect(row("recipes/1.webp")!.goneSince).toEqual(gone);
    expect(s3.keys()).toHaveLength(3);
    later(DAY + 60_000);
    await tick(r);
    expect(s3.keys()).toEqual(["media/recipes/2.webp", "media/recipes/3.webp"]);
    expect(row("recipes/1.webp")).toBeUndefined();
  });

  it("stays as long as a database copy in the bucket may refer to it", async () => {
    put("recipes/1.webp", "a");
    put("recipes/2.webp", "b");
    const r = runner(S3_CONFIG, 2);
    await nightly();
    await tick(r);
    remove("recipes/1.webp");
    later(60_000);
    await tick(r);
    later(40 * DAY); // no nightly copy since: the old one still knows the photo
    await tick(r);
    expect(s3.keys()).toContain("media/recipes/1.webp");
    await nightly();
    await tick(r);
    expect(s3.keys()).toContain("media/recipes/1.webp");
    later(DAY);
    await nightly();
    await tick(r);
    expect(s3.keys()).toEqual(["db/ohana-2026-12-11.db", "db/ohana-2026-12-12.db", "media/recipes/2.webp"]);
  });

  it("are the database copies beyond the newest BACKUP_KEEP", async () => {
    put("recipes/1.webp", "a");
    const r = runner(S3_CONFIG, 3);
    for (let i = 0; i < 5; i++) {
      await nightly(3);
      await tick(r);
      later(DAY);
    }
    expect(s3.keys().filter((k) => k.startsWith("db/"))).toEqual(["db/ohana-2026-11-03.db", "db/ohana-2026-11-04.db", "db/ohana-2026-11-05.db"]);
    // Without nightly copies the files still go up, and no copy is touched.
    put("recipes/2.webp", "b");
    await tick(runner(S3_CONFIG, 0));
    expect(s3.keys().filter((k) => k.startsWith("db/"))).toHaveLength(3);
    expect(s3.keys()).toContain("media/recipes/2.webp");
  });
});

describe("documents the database knows", () => {
  const HOUR = 60 * 60_000;
  const onDisk = (path: string) => (existsSync(join(media, path)) ? readFileSync(join(media, path)).toString() : null);

  it.each([["not encrypted", S3_CONFIG], ["encrypted", ENCRYPTED]])("come back from the bucket when they vanish from the disk (%s)", async (_, config) => {
    const doc = document("contract");
    put("recipes/1.webp", "soup");
    const r = runner(config);
    await tick(r);
    remove(doc);
    later(60_000);
    await tick(r);
    expect(onDisk(doc)).toBe("contract");
    expect(row(doc)).toMatchObject({ size: 8, goneSince: null });
    expect(state()).toMatchObject({ error: null, lastAt: now });
    expect(logs.join("\n")).toContain(doc);
  });

  it("are never deleted from the bucket, and said to be missing, while they can't be fetched", async () => {
    const doc = document("contract");
    const other = document("letter", "b.pdf");
    const r = runner(S3_CONFIG, 0);
    await tick(r);
    remove(doc);
    s3.intercept = (q) => (q.method === "GET" && q.key.endsWith(doc.slice(-64)) ? s3Error(403, "AccessDenied") : undefined);
    later(60_000);
    await tick(r);
    expect(state()).toMatchObject({ lastAt: now, pending: 0 });
    expect(told()).toEqual({ error: "1 document is missing on the server", problem: { code: "missing", documents: 1, photos: 0, unmounted: false } });
    // It doesn't hold up the rest: no waiting, nothing asked for again every minute.
    s3.forget();
    put("recipes/1.webp", "soup");
    later(60_000);
    await tick(r);
    expect(s3.keys()).toContain("media/recipes/1.webp");
    expect(s3.count("GET")).toBe(0);
    for (let day = 0; day < 40; day++) {
      later(DAY);
      await tick(r);
    }
    expect(s3.keys()).toContain(`media/${doc}`);
    expect(row(doc)!.goneSince).toBeNull();
    expect(onDisk(other)).toBe("letter");
    s3.intercept = () => undefined;
    later(2 * HOUR);
    await tick(r);
    expect(onDisk(doc)).toBe("contract");
    expect(state()!.error).toBeNull();
  });

  it("aren't taken from a damaged copy, and one cut off on the disk is replaced", async () => {
    const doc = document("contract");
    const r = runner();
    await tick(r);
    put(doc, "cont");
    later(DAY); // looked at once a day
    await tick(r);
    expect(onDisk(doc)).toBe("contract");
    remove(doc);
    s3.objects.set(`ohana/media/${doc}`, Buffer.from("c0ntract"));
    later(60_000);
    await tick(r);
    expect(onDisk(doc)).toBeNull();
    expect(state()!.error).toBe("1 document is missing on the server");
  });

  it("are taken back when they were marked as gone, also in the middle of deleting", async () => {
    const a = document("contract");
    const b = blob(Buffer.from("letter"), family!);
    const c = blob(Buffer.from("trash"), family!);
    const r = runner(S3_CONFIG, 0);
    await tick(r);
    for (const path of [a, b, c]) remove(path);
    db.update(backupObjects).set({ goneSince: new Date(now.getTime() - 31 * DAY) }).run();
    // While the first that is really gone is deleted, another one is added again.
    let first: string | null = null;
    s3.intercept = (q) => {
      if (q.method === "DELETE" && !first) {
        first = q.key.slice("ohana/media/".length);
        const added = first === b ? c : b;
        addNode(added, "new.txt", 5);
      }
      return q.method === "GET" ? s3Error(403, "AccessDenied") : undefined;
    };
    const full = runner(S3_CONFIG, 0);
    s3.intercept = ((before) => (q) => (q.query.has("list-type") ? undefined : before(q)))(s3.intercept);
    await tick(full);
    expect(row(a)!.goneSince).toBeNull();
    expect(first).not.toBeNull();
    const added = first === b ? c : b;
    expect(s3.keys().filter((k) => k.startsWith("media/"))).toEqual([`media/${a}`, `media/${added}`].sort());
  });

  it("stay when the database can't be asked", async () => {
    const doc = document("contract");
    const r = runner(S3_CONFIG, 0);
    await tick(r);
    remove(doc);
    put("recipes/1.webp", "soup");
    db.update(backupObjects).set({ goneSince: new Date(now.getTime() - 60 * DAY) }).run();
    sqlite.exec("alter table kb_versions rename to kb_versions_away");
    later(DAY);
    await tick(r);
    expect(s3.keys()).toContain(`media/${doc}`);
    expect(told()).toEqual({ error: "The backup failed: the server's log says why", problem: { code: "failed" } });
  });

  it("aren't fetched into the empty mount point of a disk that isn't mounted", async () => {
    const doc = document("contract");
    put("recipes/1.webp", "soup");
    const r = runner(S3_CONFIG, 0);
    await tick(r);
    renameSync(join(media, "files"), join(dir, "away"));
    mkdirSync(join(media, "files"));
    s3.forget();
    later(60_000);
    await tick(r);
    expect(s3.count("GET")).toBe(0);
    expect(told()).toEqual({
      error: "1 document is missing on the server: the documents' folder is empty, is its disk mounted?",
      problem: { code: "missing", documents: 1, photos: 0, unmounted: true },
    });
    expect(row(doc)!.goneSince).toBeNull();
    // The folder itself gone is no mount point.
    rmSync(join(media, "files"), { recursive: true });
    later(DAY);
    await tick(r);
    expect(onDisk(doc)).toBe("contract");
  });
});

describe("photos the database knows", () => {
  /** A recipe's photo, a member's with its original, and a person's; on the disk and in the database. */
  function photos(): string[] {
    const user = makeUser(db).id;
    const id = (family = makeFamily(db, user).id);
    const person = addPerson(db, { id: user }, id, { name: "Mia" }, now).person.id;
    const paths = ["recipes/r1_1.webp", `members/${id}/${user}_1.webp`, `members/${id}/${user}_1_original.webp`, `members/${id}/${person}_1.webp`];
    db.insert(recipes).values({ id: "r1", familyId: id, title: "Soup", listType: "KNOWN", image: paths[0], createdAt: now, updatedAt: now }).run();
    db.update(familyMembers).set({ photo: paths[1], photoOriginal: paths[2] }).where(eq(familyMembers.userId, user)).run();
    db.update(familyPeople).set({ photo: paths[3] }).where(eq(familyPeople.id, person)).run();
    for (const path of paths) put(path, `photo ${path}`);
    return paths;
  }
  const there = (path: string) => (existsSync(join(media, path)) ? readFileSync(join(media, path)).toString() : null);

  it.each([["not encrypted", S3_CONFIG], ["encrypted", ENCRYPTED]])("come back from the bucket when they vanish from the disk (%s)", async (_, config) => {
    const paths = photos();
    const r = runner(config, 0);
    await tick(r);
    for (const path of paths) remove(path);
    later(60_000);
    await tick(r);
    expect(paths.map(there)).toEqual(paths.map((p) => `photo ${p}`));
    expect(state()!.error).toBeNull();
    // As they were: nothing goes up again, nothing is left beside them.
    s3.forget();
    later(60_000);
    await tick(r);
    expect(s3.count()).toBe(0);
    expect(readdirSync(join(media, "recipes"))).toEqual(["r1_1.webp"]);
  });

  it("are never deleted from the bucket while the database refers to them, and said to be missing", async () => {
    const paths = photos();
    const doc = document("contract");
    put("recipes/old.webp", "nobody's");
    const r = runner(S3_CONFIG, 0);
    await tick(r);
    for (const path of [...paths, doc, "recipes/old.webp"]) remove(path);
    put("recipes/other.webp", "x");
    // One cut off in the bucket, the others not to be had.
    s3.objects.set(`ohana/media/${paths[0]}`, Buffer.from("photo"));
    s3.intercept = (q) => (q.method === "GET" && q.key && !q.key.endsWith(paths[0]) ? s3Error(403, "AccessDenied") : undefined);
    later(60_000);
    await tick(r);
    expect(told()).toEqual({ error: "1 document and 4 photos are missing on the server", problem: { code: "missing", documents: 1, photos: 4, unmounted: false } });
    expect(there(paths[0])).toBeNull();
    later(40 * DAY);
    await tick(r);
    expect(s3.keys()).toEqual([...paths, doc, "recipes/other.webp"].map((p) => `media/${p}`).sort());
    // Deleted in Ohana they are gone as ever; one marked before is taken back.
    db.update(familyPeople).set({ photo: null }).run();
    db.update(backupObjects).set({ goneSince: new Date(now.getTime() - 40 * DAY) }).run();
    later(DAY);
    await tick(r);
    expect(s3.keys()).not.toContain(`media/${paths[3]}`);
    expect(s3.keys()).toContain(`media/${paths[1]}`);
    expect(state()!.error).toBe("1 document and 3 photos are missing on the server");
  });

  it("that never were on this server or in the bucket are no problem of the backup's", async () => {
    const paths = photos();
    for (const path of paths) remove(path);
    put("recipes/other.webp", "x");
    await tick(runner(S3_CONFIG, 0));
    expect(state()).toMatchObject({ error: null, lastAt: now });
  });
});

describe("the media folder lost, the database intact (docs/self-hosting.md)", () => {
  it.each([["not encrypted", S3_CONFIG], ["encrypted", ENCRYPTED]])("a restore brings the files, one's own database goes back in its place (%s)", async (_, config) => {
    const live = join(dir, "live.db");
    const early = document("early", "1.pdf");
    put("recipes/1.webp", "soup");
    let r = runner(config);
    await nightly();
    await tick(r);
    // Since the last copy: a document only the database and the bucket know.
    later(10 * 60_000);
    const late = document("late", "2.pdf");
    await tick(r);
    const rows = () => db.select().from(kbNodes).all();
    const before = rows();
    const stateFile = join(dir, "files-state.json");
    checkFilesState(db, stateFile);

    // 1. Everything stopped; media/ is gone. 2. The database out of the way. 3. restore-s3.
    sqlite.close();
    rmSync(media, { recursive: true });
    mkdirSync(join(dir, "aside"));
    for (const end of ["", "-wal", "-shm"]) if (existsSync(live + end)) renameSync(live + end, join(dir, "aside", `live.db${end}`));
    const result = await restore({ databaseFile: live, mediaRoot: media }, config);
    expect(result).toMatchObject({ missing: [], damaged: [], recovered: 1 });
    // 4. One's own database back in place of the restored one. 5. Started.
    for (const end of ["", "-wal", "-shm"]) rmSync(live + end, { force: true });
    for (const name of readdirSync(join(dir, "aside"))) renameSync(join(dir, "aside", name), join(dir, name));
    sqlite = new Database(live);
    sqlite.pragma("foreign_keys = ON");
    db = drizzle(sqlite, { schema });
    expect(checkFilesState(db, stateFile)).toBe(false);
    expect(rows()).toEqual(before);
    for (const [path, text] of [[early, "early"], [late, "late"], ["recipes/1.webp", "soup"]]) {
      expect(readFileSync(join(media, path)).toString()).toBe(text);
    }
    const keys = s3.keys();
    r = runner(config);
    later(2 * 60 * 60_000);
    await tick(r);
    expect(state()!.error).toBeNull();
    expect(s3.keys()).toEqual(expect.arrayContaining(keys));
    expect(db.select().from(backupObjects).all().filter((o) => o.goneSince)).toEqual([]);
  });
});

describe("a database copy between the nights", () => {
  const HOUR = 60 * 60_000;
  const copies = () => s3.keys().filter((k) => k.startsWith("db/")).map((k) => k.slice(3));
  const copyOf = (name: string) => {
    const file = join(dir, "look.db");
    writeFileSync(file, s3.objects.get(`ohana/db/${name}`)!);
    const copy = new Database(file);
    const names = copy.prepare("select name from kb_nodes where kind = 'file' order by name").pluck().all();
    copy.close();
    return names;
  };

  it("says what is safe by when it began, not when it was done: a file that comes in meanwhile isn't", async () => {
    document("one", "1.pdf");
    const begun = now;
    let arrived: Date | null = null;
    const fetch: typeof s3.fetch = async (...args) => {
      if (!arrived && s3.keys().some((k) => k.includes("media/files/"))) {
        later(5 * 60_000);
        document("two", "2.pdf");
        arrived = now;
        later(5 * 60_000);
      }
      return s3.fetch(...args);
    };
    const r = new S3BackupRunner(db, {
      backupDir: backups, keep: 14, config: () => S3_CONFIG, client: { ...client(), fetch }, now: () => now, log: (m) => logs.push(m),
    });
    await tick(r);
    expect(arrived).not.toBeNull();
    // The app calls an import safe once both are later than it.
    expect(state()).toMatchObject({ lastAt: begun, databaseAt: begun, pending: 0 });
    later(61 * 60_000);
    const next = now;
    await tick(r);
    expect(state()).toMatchObject({ lastAt: next, databaseAt: next, pending: 0 });
    expect(copyOf(copies().at(-1)!)).toEqual(["1.pdf", "2.pdf"]);
  });

  it("goes up within an hour of changed files, at most hourly, after the files it knows", async () => {
    const r = runner();
    document("one", "1.pdf");
    await nightly();
    await tick(r);
    expect(copies()).toEqual(["ohana-2026-11-01.db"]);
    expect(state()).toMatchObject({ databaseAt: now, lastDatabase: "ohana-2026-11-01.db" });
    later(10 * 60_000);
    const doc = document("two", "2.pdf");
    await tick(r);
    expect(copies()).toHaveLength(1);
    expect(s3.keys()).toContain(`media/${doc}`);
    later(51 * 60_000); // 05:01
    s3.forget();
    const third = document("three", "3.pdf");
    await tick(r);
    expect(copies()).toEqual(["ohana-2026-11-01.db", "ohana-2026-11-01T0501.db"]);
    const puts = s3.requests.filter((q) => q.method !== "GET").map((q) => q.key);
    expect(puts.indexOf(`ohana/media/${third}`)).toBeLessThan(puts.findIndex(isCopy));
    expect(copyOf("ohana-2026-11-01T0501.db")).toEqual(["1.pdf", "2.pdf", "3.pdf"]);
    expect(state()).toMatchObject({ databaseAt: now, lastDatabase: "ohana-2026-11-01.db", pending: 0 });
    // Nothing is left beside the nightly copies here.
    expect(readdirSync(backups)).toEqual(["ohana-2026-11-01.db"]);
    // No files changed: no copy, however long.
    for (let i = 0; i < 5; i++) {
      later(2 * HOUR);
      makeUser(db);
      await tick(r);
    }
    expect(copies()).toHaveLength(2);
  });

  it("isn't made again for what the night's copy knows", async () => {
    document("one", "1.pdf");
    later(60_000);
    await nightly();
    const r = runner();
    await tick(r);
    expect(readdirSync(backups)).toEqual(["ohana-2026-11-01.db"]);
    for (let i = 0; i < 3; i++) {
      later(2 * HOUR);
      await tick(r);
    }
    expect(copies()).toEqual(["ohana-2026-11-01.db"]);
    // What changed while the night's copy waited to go up isn't in it.
    later(DAY - 6 * HOUR);
    await nightly();
    document("two", "2.pdf");
    await tick(r);
    later(2 * HOUR);
    await tick(r);
    expect(copies()).toEqual(["ohana-2026-11-01.db", "ohana-2026-11-02.db", "ohana-2026-11-02T0601.db"]);
  });

  it("keeps the newest few, and never replaces or pushes out a nightly one", async () => {
    const r = runner(S3_CONFIG, 2);
    document("0", "0.pdf");
    await nightly();
    await tick(r);
    const night = s3.objects.get("ohana/db/ohana-2026-11-01.db");
    for (let i = 1; i < 8; i++) {
      later(2 * HOUR);
      document(String(i), `${i}.pdf`);
      await tick(r);
    }
    expect(copies()).toEqual(["ohana-2026-11-01.db", "ohana-2026-11-01T1000.db", "ohana-2026-11-01T1200.db", "ohana-2026-11-01T1400.db", "ohana-2026-11-01T1600.db", "ohana-2026-11-01T1800.db"]);
    expect(s3.objects.get("ohana/db/ohana-2026-11-01.db")).toBe(night);
    // Without database copies (BACKUP_KEEP=0) there are none of these either.
    s3.objects.clear();
    document("x", "x.pdf");
    later(2 * HOUR);
    await tick(runner(S3_CONFIG, 0));
    expect(copies()).toEqual([]);
  });

  it("is what a restore takes, when it is the newest; a day still means that day's", async () => {
    const r = runner();
    document("one", "1.pdf");
    now = new Date("2026-11-01T00:10:00Z");
    document("two", "2.pdf");
    await tick(r); // 00:10, before the night's copy of that day
    later(3 * HOUR);
    document("three", "3.pdf");
    await nightly();
    await tick(r);
    expect(copies()).toEqual(["ohana-2026-11-01.db", "ohana-2026-11-01T0010.db"]);
    const into = (name: string) => ({ databaseFile: join(dir, name, "ohana.db"), mediaRoot: join(dir, name, "media") });
    expect((await restore(into("r1"))).database).toBe("ohana-2026-11-01.db");
    later(2 * HOUR);
    document("four", "4.pdf");
    await tick(r);
    expect((await restore(into("r2"))).database).toBe("ohana-2026-11-01T0510.db");
    expect((await restore({ ...into("r3"), date: "2026-11-01" })).database).toBe("ohana-2026-11-01.db");
    expect((await restore({ ...into("r4"), date: "2026-11-01T0010" })).database).toBe("ohana-2026-11-01T0010.db");
    later(20 * HOUR); // the 2nd: no night's copy of it yet
    document("five", "5.pdf");
    await tick(r);
    expect((await restore({ ...into("r5"), date: "2026-11-02" })).database).toBe("ohana-2026-11-02T0110.db");
  });

  it("isn't left behind when the storage fails", async () => {
    const r = runner();
    document("one", "1.pdf");
    s3.intercept = (q) => (isCopy(q.key) ? s3Error(403, "AccessDenied") : undefined);
    await tick(r);
    expect(existsSync(backups) ? readdirSync(backups) : []).toEqual([]);
    expect(state()!.databaseAt).toBeNull();
    s3.intercept = () => undefined;
    later(5 * 60_000);
    await tick(r);
    expect(copies()).toHaveLength(1);
  });
});

describe("contents the restored database doesn't know", () => {
  it("become files tagged as recovered, none of those deleted on purpose", async () => {
    document("one", "1.pdf");
    const trashed = blob(Buffer.from("deleted for good"), family!);
    const r = runner();
    await nightly();
    await tick(r);
    remove(trashed);
    later(60_000);
    await tick(r); // the bucket keeps it for 30 days, and knows it's gone
    later(DAY);
    await nightly();
    await tick(r);
    // Added after the last copy, all within the hour.
    const late: [string, string][] = [
      ["%PDF-1.7 x", ".pdf"],
      ["\x89PNG\r\n\x1a\n x", ".png"],
      ["\xff\xd8\xff\xe0 x", ".jpg"],
      ["\0\0\0\x18ftypheic x", ".heic"],
      ["PK\x03\x04 [Content_Types].xml word/document.xml", ".docx"],
      ["PK\x03\x04 [Content_Types].xml xl/workbook.xml", ".xlsx"],
      ["PK\x03\x04 something", ".zip"],
      ["# Auto\n\n\u00c3\u0096l: 5W-30\n", ".txt"], // "Öl" as UTF-8
      ["\xd6l: 5W-30", ".bin"], // Latin-1
      ["\0\x01\x02", ".bin"],
    ];
    const paths = late.map(([text]) => blob(Buffer.from(text, "latin1"), family!));
    const unknown = blob(Buffer.from("a new family's"), "11111111-2222-3333-4444-555555555555");
    later(60_000);
    await tick(r);
    const result = await restore();
    expect(result).toMatchObject({ database: "ohana-2026-11-02.db", missing: [], recovered: late.length, unknown: [unknown] });
    const file = join(dir, "restored", "ohana.db");
    const copy = new Database(file);
    const names = copy.prepare("select n.name from kb_nodes n, json_each(n.tags) t where t.value = 'Recovered' order by n.name").pluck().all();
    expect(names).toEqual(late.map(([, ext], i) => `${paths[i].slice(-64).slice(0, 12)}${ext}`).sort());
    expect(copy.prepare("select count(*) from kb_documents where node_id is not null").pluck().get()).toBe(late.length);
    expect(copy.prepare("select count(*) from kb_nodes where hash = ?").pluck().get(trashed.slice(-64))).toBe(0);
    copy.close();
  });
});

describe("what members are told", () => {
  it("is a code and a plain sentence: no path, no family, no address; the log has the rest", async () => {
    const doc = document("contract");
    put(doc, "damaged!");
    await tick(runner());
    expect(told()).toEqual({ error: "1 file couldn't be backed up", problem: { code: "unreadable", files: 1 } });
    expect(logs.join("\n")).toContain(doc);
    const after = async (failure: Response | Error) => {
      later(2 * 60 * 60_000);
      s3.intercept = () => failure;
      await tick(runner());
      return told();
    };
    expect(await after(s3Error(403, "AccessDenied", "arn:aws:iam::1234:user/anna on family-backup"))).toEqual({
      error: "The backup storage refused it (403)", problem: { code: "refused", status: 403 },
    });
    expect(logs.join("\n")).toContain("arn:aws:iam::1234");
    expect(await after(new TypeError("fetch failed"))).toEqual({ error: "The backup storage can't be reached", problem: { code: "unreachable" } });
    expect(await after(new Response("<html>", { status: 200 }))).toEqual({ error: "The backup storage doesn't answer as it should", problem: { code: "bad_answer" } });
  });

  it("has a code for every failure, and nothing of its details", () => {
    const secret = "/data/files/family-aaaa/secret.pdf at s3.example.com";
    const failures: [unknown, Problem, string][] = [
      [new BackupProblem({ code: "not_set_up" }, secret), { code: "not_set_up" }, "The backup isn't set up correctly: the server's log says why"],
      [new HttpError(507, secret), { code: "disk_full" }, "The server's disk is full"],
      [new S3Error(secret, 0), { code: "unreachable" }, "The backup storage can't be reached"],
      [new S3Error(secret, 200), { code: "bad_answer" }, "The backup storage doesn't answer as it should"],
      [new S3Error(secret, 503, "SlowDown"), { code: "refused", status: 503 }, "The backup storage refused it (503)"],
      [new BackupProblem({ code: "unreadable", files: 3 }, secret), { code: "unreadable", files: 3 }, "3 files couldn't be backed up"],
      [new BackupProblem({ code: "media_empty" }, secret), { code: "media_empty" }, "The media folder is empty: is its disk mounted?"],
      [new Error(secret), { code: "failed" }, "The backup failed: the server's log says why"],
      [secret, { code: "failed" }, "The backup failed: the server's log says why"],
    ];
    for (const [failure, problem, sentence] of failures) {
      expect(publicProblem(failure)).toEqual(problem);
      expect(problemText(publicProblem(failure))).toBe(sentence);
      expect(logMessage(failure)).toContain(secret);
    }
    const missing = (documents: number, photos: number, unmounted = false) => problemText({ code: "missing", documents, photos, unmounted });
    expect(missing(2, 0)).toBe("2 documents are missing on the server");
    expect(missing(0, 1)).toBe("1 photo is missing on the server");
    expect(missing(1, 1, true)).toBe("1 document and 1 photo are missing on the server: the documents' folder is empty, is its disk mounted?");
  });

  it("keeps the sentence of a database from before the codes, until the next run", async () => {
    const before = new Database(":memory:");
    applyMigrations(before, (tag) => tag < "0045");
    before.exec("insert into backup_state(id, pending, error, updated_at) values (1, 2, 'The server''s disk is full', 1)");
    applyMigrations(before, (tag) => tag >= "0045");
    expect(before.prepare("select pending, error, problem from backup_state").all()).toEqual([{ pending: 2, error: "The server's disk is full", problem: null }]);
    // Once a run goes through or fails, both are its own.
    db.insert(backupState).values({ id: 1, error: "The server's disk is full", updatedAt: START }).run();
    await tick(runner());
    expect(told()).toEqual({ error: null, problem: null });
  });
});

describe("the bucket and what is remembered of it", () => {
  it("are compared after a start, a day later and with a new copy: what is missing goes up again", async () => {
    const doc = blob(Buffer.from("contract"));
    put("recipes/1.webp", "a");
    await nightly();
    await tick(runner());
    const all = s3.keys();
    // Another bucket.
    s3.objects.clear();
    const r = runner();
    await tick(r);
    expect(s3.keys()).toEqual(all);
    // Damaged or deleted there: noticed the next day.
    s3.objects.set(`ohana/media/${doc}`, Buffer.from("contr"));
    s3.objects.delete("ohana/media/recipes/1.webp");
    later(60_000);
    await tick(r);
    expect(s3.keys()).not.toEqual(all);
    later(DAY);
    await tick(r);
    expect(s3.keys()).toEqual(all);
    expect(s3.objects.get(`ohana/media/${doc}`)!.toString()).toBe("contract");
  });

  it("agree again after the database was restored, without uploading documents twice or replacing a copy", async () => {
    const doc = blob(Buffer.from("contract"));
    await nightly();
    await tick(runner());
    const good = s3.objects.get("ohana/db/ohana-2026-11-01.db");
    db.delete(backupObjects).run();
    db.delete(backupState).run();
    makeUser(db); // the copy made now is another one
    rmSync(backups, { recursive: true });
    await nightly();
    s3.forget();
    await tick(runner());
    expect(s3.count("PUT")).toBe(0);
    expect(row(doc)).toMatchObject({ size: 8, goneSince: null });
    expect(s3.objects.get("ohana/db/ohana-2026-11-01.db")).toBe(good);
    expect(state()).toMatchObject({ lastDatabase: "ohana-2026-11-01.db", pending: 0 });
  });

  it("are read page by page", async () => {
    s3.pageSize = 2;
    for (let i = 0; i < 7; i++) put(`recipes/${i}.webp`, String(i));
    await tick(runner());
    s3.forget();
    await tick(runner());
    expect(s3.count("PUT")).toBe(0);
    expect(s3.count("GET")).toBeGreaterThanOrEqual(4);
  });

  it("start anew with encryption: nothing readable, not even the names", async () => {
    const doc = blob(Buffer.from("SECRET contract"));
    put("recipes/1.webp", "a");
    await nightly();
    await tick(runner());
    const plain = s3.keys();
    await tick(runner(ENCRYPTED));
    const sealed = s3.keys().filter((k) => !plain.includes(k));
    expect(sealed).toHaveLength(3);
    for (const key of sealed) {
      expect(key).toMatch(/^encrypted-[0-9a-f]{16}\/(media\/[0-9a-f]{64}|db\/ohana-2026-11-01\.db)$/);
      const bytes = s3.objects.get(`ohana/${key}`)!.toString("latin1");
      for (const text of ["SECRET", "SQLite format", "family-aaaa", doc.slice(-64)]) expect(bytes).not.toContain(text);
    }
    expect(logs.join("\n")).toContain("still holds an unencrypted backup");
    // Once there, nothing goes up again.
    s3.forget();
    await tick(runner(ENCRYPTED));
    expect(s3.count("PUT")).toBe(0);
  });
});

describe("the restore", () => {
  /** A family with a document, an earlier version of it and a photo, backed up. */
  async function backedUp(config: BackupS3Config) {
    const user = makeUser(db);
    const family = makeFamily(db, user.id);
    const current = randomBytes(3000);
    const earlier = Buffer.from("first version");
    const paths = [blob(current, family.id), blob(earlier, family.id)];
    put("recipes/1.webp", "soup");
    const base = { familyId: family.id, change: 1, createdAt: now, updatedAt: now };
    db.insert(kbFilesState).values({ familyId: family.id, epoch: "before", change: 2 }).onConflictDoUpdate({ target: kbFilesState.familyId, set: { epoch: "before" } }).run();
    db.insert(kbNodes).values({ ...base, id: "n1", kind: "file", name: "a.pdf", nameKey: "a.pdf", hash: paths[0].slice(-64), size: 3000 }).run();
    db.insert(kbVersions).values({ familyId: family.id, nodeId: "n1", hash: paths[1].slice(-64), size: earlier.length, mtime: 0, replacedAt: now }).run();
    await nightly();
    await tick(runner(config));
    return { family, paths, current, earlier };
  }

  it.each([["not encrypted", S3_CONFIG], ["encrypted", ENCRYPTED]])("brings everything back from the bucket alone (%s)", async (_, config) => {
    const { family, paths, current, earlier } = await backedUp(config);
    s3.pageSize = 2;
    const result = await restore({}, config);
    expect(result).toEqual({
      database: "ohana-2026-11-01.db", files: 3, bytes: 3000 + earlier.length + 4, documents: 2, damaged: [], missing: [], recovered: 0, unknown: [],
    });
    expect(restored(paths[0])).toEqual(current);
    expect(restored(paths[1])).toEqual(earlier);
    expect(restored("recipes/1.webp").toString()).toBe("soup");
    const copy = new Database(join(dir, "restored", "ohana.db"));
    expect(copy.prepare("select id from families").all()).toEqual([{ id: family.id }]);
    // Devices have seen changes this copy doesn't know: they read their files anew.
    expect(copy.prepare("select epoch from kb_files_state").get()).not.toEqual({ epoch: "before" });
    copy.close();
    await expect(restore({}, config)).rejects.toThrow("There is a database already");
  });

  it("takes the copy of a day, and says which there are", async () => {
    const r = runner();
    put("recipes/1.webp", "a");
    for (let i = 0; i < 2; i++) {
      makeUser(db, { email: `u${i}@example.org` });
      await nightly();
      await tick(r);
      later(DAY);
    }
    await expect(restore({ date: "2026-10-01" })).rejects.toThrow("There is no copy of 2026-10-01. There are: 2026-11-01, 2026-11-02");
    expect((await restore({ date: "2026-11-01" })).database).toBe("ohana-2026-11-01.db");
    const copy = new Database(join(dir, "restored", "ohana.db"), { readonly: true });
    expect(copy.prepare("select email from users").all()).toEqual([{ email: "u0@example.org" }]);
    copy.close();
  });

  it("says why there is nothing to restore", async () => {
    await expect(restore()).rejects.toThrow("The bucket holds no backup here");
    await backedUp(ENCRYPTED);
    await expect(restore()).rejects.toThrow("is encrypted: set the BACKUP_S3_ENCRYPTION_KEY");
    const other = { ...ENCRYPTED, encryptionKey: randomBytes(32) };
    await expect(restore({}, other)).rejects.toThrow("wasn't made with this BACKUP_S3_ENCRYPTION_KEY");
    expect(existsSync(join(dir, "restored"))).toBe(false);
  });

  it("reports what is missing or damaged and keeps the rest", async () => {
    const { paths } = await backedUp(S3_CONFIG);
    s3.objects.set(`ohana/media/${paths[0]}`, randomBytes(3000));
    s3.objects.delete(`ohana/media/${paths[1]}`);
    s3.objects.set("ohana/media/../../evil.txt", Buffer.from("x"));
    const result = await restore();
    expect(result.missing.sort()).toEqual([...paths].sort());
    expect(result.damaged).toHaveLength(2);
    expect(result.damaged.join("\n")).toContain("the file is damaged");
    expect(result.damaged.join("\n")).toContain("Not a file of a backup: ../../evil.txt");
    expect(existsSync(join(dir, "evil.txt"))).toBe(false);
    expect(existsSync(join(dir, "restored", "media", paths[0]))).toBe(false);
    expect(restored("recipes/1.webp").toString()).toBe("soup");
    expect(existsSync(join(dir, "restored", "ohana.db"))).toBe(true);
  });

  it("doesn't take an encrypted object for another one, nor one cut off", async () => {
    const { paths } = await backedUp(ENCRYPTED);
    const keys = s3.keys().filter((k) => k.includes("/media/")).map((k) => `ohana/${k}`);
    const [a, b, c] = keys.map((k) => s3.objects.get(k)!);
    s3.objects.set(keys[0], b);
    s3.objects.set(keys[1], a);
    s3.objects.set(keys[2], c.subarray(0, -1));
    const result = await restore({}, ENCRYPTED);
    expect(result.files).toBe(0);
    expect(result.damaged).toHaveLength(3);
    expect(result.missing.sort()).toEqual([...paths].sort());
  });

  it("goes on after a connection that broke off, without fetching twice what is there", async () => {
    await backedUp(S3_CONFIG);
    s3.intercept = (q) => (q.method === "GET" && q.key.endsWith("recipes/1.webp") ? new TypeError("fetch failed") : undefined);
    await expect(restore()).rejects.toThrow("The storage can't be reached");
    expect(existsSync(join(dir, "restored", "ohana.db"))).toBe(false);
    s3.intercept = () => undefined;
    expect(await restore()).toMatchObject({ files: 3, missing: [], damaged: [] });
  });

  it("refuses a damaged database copy", async () => {
    put("recipes/1.webp", "a");
    await nightly();
    await tick(runner());
    s3.objects.set("ohana/db/ohana-2026-11-01.db", randomBytes(5000));
    await expect(restore()).rejects.toThrow("The database copy is damaged");
    expect(existsSync(join(dir, "restored", "ohana.db"))).toBe(false);
  });
});
