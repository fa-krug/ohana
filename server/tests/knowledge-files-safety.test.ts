// The family's files are the originals: what must not lose them. Contents the server says it has
// are on its disk (a re-import repairs a missing one), nothing is confirmed before it would survive
// a power cut, a database that was put back is noticed, a family's files go with it even when the
// server dies in between, and an agent token doesn't change files by way of the assistant.

import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, truncateSync, writeFileSync } from "node:fs";
import * as fs from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import Database from "better-sqlite3";
import { eq } from "drizzle-orm";
import { drizzle } from "drizzle-orm/better-sqlite3";
import { migrate } from "drizzle-orm/better-sqlite3/migrator";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

// Watched, not changed: in which order the disk is written.
const disk = vi.hoisted(() => ({ calls: [] as string[], failDelete: false }));
vi.mock("node:fs", async (original) => {
  const real = await original<typeof import("node:fs")>();
  const names = new Map<number, string>();
  return {
    ...real,
    openSync: (path: string, ...rest: [string?, number?]) => {
      const fd = real.openSync(path, ...(rest as [string]));
      names.set(fd, String(path));
      return fd;
    },
    fsyncSync: (fd: number) => {
      disk.calls.push(`sync ${names.get(fd)}`);
      real.fsyncSync(fd);
    },
    renameSync: (from: string, to: string) => {
      disk.calls.push(`rename ${to}`);
      real.renameSync(from, to);
    },
    rmSync: (path: string, options?: fs.RmOptions) => {
      if (disk.failDelete && options?.recursive) throw new Error("the server died");
      real.rmSync(path, options);
    },
  };
});

import type { Db } from "@/lib/db";
import * as schema from "@/lib/db/schema";
import { chats, families, kbFilesState, kbNodes } from "@/lib/db/schema";
import { deleteFamily } from "@/lib/families/manage";
import { createToken } from "@/lib/auth/tokens";
import { runTool, type ToolContext, TOOLS } from "@/lib/assistant/tools";
import { blobPath } from "@/lib/knowledge/files/blobs";
import { FILES_STATE_FILE, checkFilesState, rememberFilesState } from "@/lib/knowledge/files/watermark";
import { cleanup } from "@/lib/maintenance/cleanup";
import { type AssistantTest, assistantTest, configureDocuments, net } from "@/lib/test/assistant";
import { createTestDb } from "@/lib/test/db";
import { NOW, makeFamily, makeUser } from "@/lib/test/factories";
import { filesCaller, filesOnDisk, mediaFolder, sha } from "@/lib/test/files";

const F = "/knowledge/files";
const DAY = 24 * 60 * 60 * 1000;

let db: Db;
let media: ReturnType<typeof mediaFolder>;
let editorId: string;
let familyId: string;
let edit: ReturnType<typeof filesCaller>;

beforeEach(() => {
  db = createTestDb();
  media = mediaFolder();
  editorId = makeUser(db, { name: "Anna" }).id;
  familyId = makeFamily(db, editorId).id;
  edit = filesCaller(db, familyId, editorId);
  disk.calls.length = 0;
  disk.failDelete = false;
});

afterEach(() => {
  disk.failDelete = false;
  media.clean();
});

async function upload(name: string, content = name, params: Record<string, string> = {}, call = edit) {
  const res = await call("PUT", `${F}/upload?${new URLSearchParams({ name, hash: sha(content), ...params })}`, content);
  return { ...res, item: res.data.item };
}
const blob = (content: string) => blobPath(familyId, sha(content));
const read = async (id: string, version = "") => (await edit("GET", `${F}/items/${id}/content${version && `?version=${version}`}`)).bytes.toString();

describe("contents the server says it has", () => {
  it("lookup doesn't know a file whose contents are gone or cut off", async () => {
    await upload("a.txt", "contract");
    const look = async () => (await edit("GET", `${F}/lookup?hash=${sha("contract")}`)).status;
    expect(await look()).toBe(200);
    truncateSync(blob("contract"), 3);
    expect(await look()).toBe(404);
    rmSync(blob("contract"));
    expect(await look()).toBe(404);
  });

  it("an import of contents the family has puts them back when they are missing or damaged", async () => {
    const { item } = await upload("a.txt", "contract");
    for (const damage of [() => rmSync(blob("contract")), () => writeFileSync(blob("contract"), "c0ntract"), () => truncateSync(blob("contract"), 3)]) {
      damage();
      const again = await upload("b.txt", "contract", { ifNew: "1", source: "inbox" });
      expect([again.status, again.data.duplicate, again.item.id]).toEqual([200, true, item.id]);
      expect(await read(item.id)).toBe("contract");
    }
    expect(filesOnDisk(media.dir, familyId)).toEqual({ blobs: [sha("contract")], temps: 0 });
  });

  it("the same contents sent again for a file put them back too", async () => {
    const { item } = await upload("a.txt", "contract");
    rmSync(blob("contract"));
    expect((await edit("PUT", `${F}/items/${item.id}/content?base=${item.hash}`, "contract")).status).toBe(200);
    expect(await read(item.id)).toBe("contract");
  });

  it("a version isn't brought back, nor served, without its contents", async () => {
    const { item } = await upload("a.txt", "one");
    await edit("PUT", `${F}/items/${item.id}/content?base=${item.hash}`, "two");
    rmSync(blob("one"));
    vi.spyOn(console, "error").mockImplementation(() => {});
    expect((await edit("POST", `${F}/items/${item.id}/versions/${sha("one")}/restore`)).status).toBe(404);
    expect((await edit("GET", `${F}/items/${item.id}`)).data.item.hash).toBe(sha("two"));
    truncateSync(blob("two"), 1);
    expect((await edit("GET", `${F}/items/${item.id}/content`)).status).toBe(404);
    vi.restoreAllMocks();
  });
});

describe("a power cut", () => {
  it("a blob's folders are on the disk before the row that needs it is", async () => {
    const path = blob("contract");
    const { status } = await upload("a.txt", "contract");
    expect(status).toBe(201);
    const root = join(media.dir, "files", familyId);
    const renamed = disk.calls.indexOf(`rename ${path}`);
    expect(renamed).toBeGreaterThanOrEqual(0);
    const after = disk.calls.slice(renamed + 1);
    expect(after).toContain(`sync ${join(root, path.split("/").at(-2)!)}`);
    // The folder made for it, in the one above.
    expect(disk.calls).toContain(`sync ${root}`);
  });

  it("the server's and the worker's database writes through at every commit", async () => {
    const dir = mkdtempSync(join(tmpdir(), "ohana-sync-"));
    const before = process.env.DATABASE_FILE;
    process.env.DATABASE_FILE = join(dir, "ohana.db");
    try {
      vi.resetModules();
      const { sqlite } = await import("@/lib/db/client");
      expect(sqlite.pragma("journal_mode", { simple: true })).toBe("wal");
      expect(sqlite.pragma("synchronous", { simple: true })).toBe(2); // FULL
      sqlite.close();
    } finally {
      if (before === undefined) delete process.env.DATABASE_FILE;
      else process.env.DATABASE_FILE = before;
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe("a database that was put back", () => {
  let dir: string;
  let file: string;
  let sqlite: Database.Database;
  let live: Db;
  const open = () => {
    sqlite = new Database(file);
    sqlite.pragma("foreign_keys = ON");
    live = drizzle(sqlite, { schema });
  };
  const anchor = async (call: typeof edit) => (await call("GET", `${F}/anchor`)).data.anchor as string;
  const stateFile = () => join(dir, FILES_STATE_FILE);

  beforeEach(() => {
    dir = mkdtempSync(join(tmpdir(), "ohana-back-"));
    file = join(dir, "ohana.db");
    open();
    migrate(live, { migrationsFolder: "./drizzle" });
  });
  afterEach(() => {
    sqlite.close();
    rmSync(dir, { recursive: true, force: true });
  });

  it("has the devices read their files anew, and shows what it doesn't know", async () => {
    const user = makeUser(live, { name: "Eve" }).id;
    const family = makeFamily(live, user).id;
    const log = vi.spyOn(console, "log").mockImplementation(() => {});
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    // A first start, and normal ones: nothing to see.
    expect(checkFilesState(live, stateFile())).toBe(false);
    let call = filesCaller(live, family, user);
    await upload("a.txt", "a", {}, call);
    const epoch = live.select().from(kbFilesState).get()!.epoch;
    rememberFilesState(live, stateFile());
    expect(checkFilesState(live, stateFile())).toBe(false);
    await upload("b.txt", "b", {}, call); // changes it hadn't noted yet when it stopped
    expect(checkFilesState(live, stateFile())).toBe(false);
    expect(live.select().from(kbFilesState).get()!.epoch).toBe(epoch);

    // The night's copy; then a day's work; then the copy is put back.
    await sqlite.backup(join(dir, "copy.db"));
    await upload("c.pdf", "%PDF-1.7 contract", {}, call);
    const since = await anchor(call);
    rememberFilesState(live, stateFile());
    sqlite.close();
    writeFileSync(file, readFileSync(join(dir, "copy.db")));
    for (const end of ["-wal", "-shm"]) rmSync(file + end, { force: true });
    open();
    call = filesCaller(live, family, user);
    expect(checkFilesState(live, stateFile())).toBe(true);
    expect((await call("GET", `${F}/changes?since=${since}`)).status).toBe(410);
    // The contract isn't lost unseen: its contents are there, the name isn't.
    const names = async (id: string) => (await call("GET", `${F}/items/${id}/children`)).data.items.map((i: { name: string }) => i.name);
    const recovered = `${sha("%PDF-1.7 contract").slice(0, 12)}.pdf`;
    expect(await names("root")).toEqual([recovered, "a.txt", "b.txt"]);
    const back = live.select().from(kbNodes).where(eq(kbNodes.name, recovered)).get()!;
    expect(back).toMatchObject({ tags: '["Recovered"]', kind: "file" });
    expect(live.select().from(kbNodes).where(eq(kbNodes.kind, "folder")).all()).toHaveLength(1);
    // Once, not at every start from then on.
    const now = live.select().from(kbFilesState).get()!.epoch;
    expect(checkFilesState(live, stateFile())).toBe(false);
    expect(live.select().from(kbFilesState).get()!.epoch).toBe(now);
    log.mockRestore();
    warn.mockRestore();
  });

  it("is noticed when the copy is from before the family had files, or before the last time", async () => {
    const user = makeUser(live, { name: "Eve" }).id;
    const family = makeFamily(live, user).id;
    const quiet = [vi.spyOn(console, "log"), vi.spyOn(console, "warn")].map((s) => s.mockImplementation(() => {}));
    writeFileSync(stateFile(), JSON.stringify({ families: { [family]: { epoch: "then", change: 5 } } }));
    expect(checkFilesState(live, stateFile())).toBe(true);
    expect(checkFilesState(live, stateFile())).toBe(false);
    await upload("a.txt", "a", {}, filesCaller(live, family, user));
    writeFileSync(stateFile(), JSON.stringify({ families: { [family]: { epoch: "another", change: 1 } } }));
    expect(checkFilesState(live, stateFile())).toBe(true);
    // A file that can't be read says nothing: as a first start.
    writeFileSync(stateFile(), "{");
    expect(checkFilesState(live, stateFile())).toBe(false);
    for (const s of quiet) s.mockRestore();
  });
});

describe("a deleted family", () => {
  it("leaves no files, also when the server died before it deleted them", async () => {
    const other = makeFamily(db, editorId).id;
    await upload("a.txt", "a", {}, filesCaller(db, other, editorId));
    mkdirSync(join(media.dir, "members", other), { recursive: true });
    writeFileSync(join(media.dir, "members", other, "x.webp"), "face");
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    disk.failDelete = true;
    deleteFamily(db, { id: editorId }, other);
    disk.failDelete = false;
    expect(db.select().from(families).where(eq(families.id, other)).get()).toBeUndefined();
    expect(existsSync(join(media.dir, "files", other))).toBe(true);
    cleanup(db, NOW);
    expect(existsSync(join(media.dir, "files", other))).toBe(false);
    expect(existsSync(join(media.dir, "members", other))).toBe(false);
    warn.mockRestore();
  });

  it("but a folder nobody deleted stays, and is told once", async () => {
    const unknown = "11111111-2222-3333-4444-555555555555";
    const hash = sha("theirs");
    const path = join(media.dir, "files", unknown, hash.slice(0, 2), hash);
    mkdirSync(join(path, ".."), { recursive: true });
    writeFileSync(path, "theirs");
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    for (const at of [0, 2, 4]) cleanup(db, new Date(NOW.getTime() + at * 60 * DAY));
    expect(existsSync(path)).toBe(true);
    expect(warn.mock.calls.filter(([m]) => String(m).includes(unknown))).toHaveLength(1);
    warn.mockRestore();
  });
});

describe("an agent token and the assistant", () => {
  let t: AssistantTest;
  beforeEach(async () => {
    t = assistantTest();
    await configureDocuments(t);
    edit = filesCaller(t.db, t.familyId, t.editor.id);
    await upload("a.txt", "a");
  });
  afterEach(() => t.stop());

  const CONTEXT = { page: "overview", year: 2026, lang: "en", today: "2026-11-02", knowledgeFiles: true };
  const tools = () => (net.aiBody?.tools ?? []).map((x: { function: { name: string } }) => x.function.name).filter((n: string) => /_knowledge_(files|notes)$/.test(n)).sort();
  const idle = async (id: string) => {
    for (;;) {
      const { data } = await t.call("GET", `${t.ai}/chats/${id}`);
      if (data.chat.status === "idle" && !data.chat.queued?.length) return;
      await new Promise((r) => setTimeout(r, 5));
    }
  };
  const agent = () => t.as(createToken(t.db, { userId: t.editor.id, kind: "api", familyId: t.familyId }, new Date()).token);

  it("turns it starts, continues or queues change no files; the user's own do", async () => {
    const ALL = ["change_knowledge_files", "list_knowledge_files", "write_knowledge_notes"];
    const started = await agent()("POST", `${t.ai}/chats`, { text: "hello", ...CONTEXT, agent: false });
    expect(started.status).toBe(200);
    const id = started.data[0].data.id;
    await idle(id);
    expect(tools()).toEqual(["list_knowledge_files"]);
    expect(String(net.aiBody.messages[0].content)).not.toContain("change_knowledge_files");
    // The user goes on in the same chat.
    await t.call("POST", `${t.ai}/chats/${id}/messages`, { text: "hello again", ...CONTEXT });
    await idle(id);
    expect(tools()).toEqual(ALL);
    // The agent again, with a message that waits its turn.
    net.aiBody = null;
    expect((await agent()("POST", `${t.ai}/chats/${id}/queue`, { text: "and now", ...CONTEXT })).status).toBe(202);
    await idle(id);
    expect(tools()).toEqual(["list_knowledge_files"]);
    // Nobody can claim to be one, or not to be, in the body.
    await t.call("POST", `${t.ai}/chats/${id}/messages`, { text: "me", ...CONTEXT, agent: true });
    await idle(id);
    expect(tools()).toEqual(ALL);
    expect(JSON.parse(t.db.select().from(chats).where(eq(chats.id, id)).get()!.context)).not.toHaveProperty("agent");
  });

  it("is checked again as a tool runs", async () => {
    const ctx = { db: t.db, familyId: t.familyId, userId: t.editor.id, lang: "en", knowledge: true, filesOnServer: true, agent: true } as unknown as ToolContext;
    for (const [name, args] of [
      ["change_knowledge_files", { ops: [{ op: "trash", item: "a.txt" }] }],
      ["write_knowledge_notes", { ops: [{ op: "create", path: "x", content: "x" }] }],
    ] as const) {
      const res = await runTool(name, JSON.stringify(args), ctx, new Set(Object.keys(TOOLS)));
      expect([name, res.ok]).toEqual([name, false]);
    }
    expect((await edit("GET", `${F}/items/root/children`)).data.items.map((i: { name: string }) => i.name)).toEqual(["a.txt"]);
  });
});
