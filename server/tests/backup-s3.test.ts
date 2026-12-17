import { createHash, randomBytes } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import Database from "better-sqlite3";
import { drizzle } from "drizzle-orm/better-sqlite3";
import { migrate } from "drizzle-orm/better-sqlite3/migrator";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { Db } from "@/lib/db";
import * as schema from "@/lib/db/schema";
import { backupObjects, backupState, kbFilesState, kbNodes, kbVersions } from "@/lib/db/schema";
import { backupDatabase } from "@/lib/maintenance/backup";
import { S3BackupRunner } from "@/lib/maintenance/s3/backup";
import { S3Client } from "@/lib/maintenance/s3/client";
import type { BackupS3Config } from "@/lib/maintenance/s3/config";
import { restoreBackup, type RestoreOptions } from "@/lib/maintenance/s3/restore";
import { makeFamily, makeUser } from "@/lib/test/factories";
import { FakeS3, S3_CONFIG, s3Error } from "@/lib/test/s3";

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
  now = START;
  logs = [];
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
    put("files/family-aaaa/.tmp/x.part", "unfinished");
    put("files/family-aaaa/ab/notes.txt", "not a document");
    await nightly();
    const r = runner();
    expect(await tick(r)).toBe(true);
    expect(s3.keys()).toEqual(["db/ohana-2026-11-01.db", "media/members/f/a.webp", "media/recipes/1_1.webp", `media/${doc}`].sort());
    const puts = s3.requests.filter((q) => q.method !== "GET").map((q) => q.key);
    expect(puts.findIndex((k) => k.includes("/db/"))).toBeGreaterThan(puts.findLastIndex((k) => k.includes("/media/")));
    expect(state()).toMatchObject({ lastAt: now, lastDatabase: "ohana-2026-11-01.db", pending: 0, error: null });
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
    expect(state()).toMatchObject({ error: "The backup isn't set up completely: BACKUP_S3_BUCKET missing", lastAt: null });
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
    expect(state()).toMatchObject({ error: "The storage refused PUT: 403 AccessDenied: Not yours", lastAt: null, lastDatabase: null });
    expect(state()!.pending).toBeGreaterThanOrEqual(2); // the file and the copy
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
    expect(state()).toMatchObject({ error: null, pending: 0, lastAt: now, lastDatabase: "ohana-2026-11-01.db" });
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
    expect(state()!.error).toBe(`1 file couldn't be backed up: ${doc}: The contents don't have their SHA-256: the file is damaged`);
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
      expect(state()!.error).toBe("The media folder is empty although files were backed up: is its disk mounted?");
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
      database: "ohana-2026-11-01.db", files: 3, bytes: 3000 + earlier.length + 4, documents: 2, damaged: [], missing: [],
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
