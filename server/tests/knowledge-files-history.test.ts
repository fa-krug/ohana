// The history of the family's files: who wrote each version and when, by every way contents come
// to a file; bringing a version back and undoing that; who sees and changes it; accounts that are
// gone; and the migration that brought it.

import Database from "better-sqlite3";
import { eq } from "drizzle-orm";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { runTool, type ToolContext, TOOLS } from "@/lib/assistant/tools";
import type { Db } from "@/lib/db";
import { kbNodes, kbVersions, users } from "@/lib/db/schema";
import { removeMember } from "@/lib/families/members";
import { recoverContents } from "@/lib/knowledge/files/recover";
import { allowDocuments } from "@/lib/test/assistant";
import { applyMigrations, createTestDb } from "@/lib/test/db";
import { NOW, makeFamily, makeUser } from "@/lib/test/factories";
import { filesCaller, filesOnDisk, mediaFolder, sha } from "@/lib/test/files";

const F = "/knowledge/files";
const MINUTE = 60_000;

let db: Db;
let media: ReturnType<typeof mediaFolder>;
let now: Date;
let anna: string;
let carl: string;
let familyId: string;
let asAnna: ReturnType<typeof filesCaller>;
let asCarl: ReturnType<typeof filesCaller>;
let asBen: ReturnType<typeof filesCaller>;

beforeEach(() => {
  db = createTestDb();
  media = mediaFolder();
  now = NOW;
  anna = makeUser(db, { name: "Anna" }).id;
  carl = makeUser(db, { name: "", email: "carl.private@example.org" }).id;
  const ben = makeUser(db, { name: "Ben" }).id;
  familyId = makeFamily(db, anna, [{ userId: carl, role: "editor" }, { userId: ben, role: "viewer" }]).id;
  [asAnna, asCarl, asBen] = [anna, carl, ben].map((id) => filesCaller(db, familyId, id, () => now));
});

afterEach(() => media.clean());

const at = (minutes: number) => (now = new Date(NOW.getTime() + minutes * MINUTE)).toISOString();

async function upload(name: string, content: string, params: Record<string, string> = {}) {
  const res = await asAnna("PUT", `${F}/upload?${new URLSearchParams({ name, ...params })}`, content);
  expect(res.status).toBeLessThan(300);
  return res.data.item;
}
const put = async (call: typeof asAnna, id: string, base: string, content: string) => {
  const res = await call("PUT", `${F}/items/${id}/content?base=${sha(base)}`, content);
  expect(res.status).toBe(200);
};
const restore = (call: typeof asAnna, id: string, content: string) => call("POST", `${F}/items/${id}/versions/${sha(content)}/restore`);

/** The history as [contents, who, when, replaced], the current one first. */
async function history(id: string, contents: string[], call = asAnna) {
  const { data } = await call("GET", `${F}/items/${id}/versions`);
  const name = new Map(contents.map((c) => [sha(c), c]));
  return [data.current, ...data.versions].map((v) => [name.get(v.hash), v.author?.name ?? null, v.writtenAt, v.replacedAt]);
}

describe("who wrote a version, and when", () => {
  it("an upload, new contents, a restore and its undo", async () => {
    const t0 = at(0);
    const a = await upload("a.txt", "one", { mtime: "5" });
    expect((await asBen("GET", `${F}/items/${a.id}/versions`)).data).toEqual({
      current: { hash: sha("one"), size: 3, mtime: 5, writtenAt: t0, author: { id: anna, name: "Anna" }, replacedAt: null },
      versions: [],
    });

    // By name as the family shows them, never the whole address.
    const t1 = at(1);
    await put(asCarl, a.id, "one", "two");
    expect(await history(a.id, ["one", "two"])).toEqual([["two", "carl.private", t1, null], ["one", "Anna", t0, t1]]);

    // The same contents again, another time, name or tag: nobody wrote anything.
    at(2);
    expect((await asAnna("PUT", `${F}/items/${a.id}/content?base=${sha("two")}&mtime=9`, "two")).data.item.mtime).toBe(9);
    await asAnna("PATCH", `${F}/items/${a.id}`, { name: "b.txt", tags: ["x"] });
    expect((await history(a.id, ["two"]))[0]).toEqual(["two", "carl.private", t1, null]);

    const t3 = at(3);
    expect((await restore(asAnna, a.id, "one")).data.item.hash).toBe(sha("one"));
    expect(await history(a.id, ["one", "two"])).toEqual([["one", "Anna", t3, null], ["two", "carl.private", t1, t3]]);
    // The contents it has already: nothing happens.
    at(4);
    expect((await restore(asCarl, a.id, "one")).status).toBe(200);
    expect(await history(a.id, ["one", "two"])).toEqual([["one", "Anna", t3, null], ["two", "carl.private", t1, t3]]);

    // Undone: both are still there.
    const t5 = at(5);
    expect((await restore(asCarl, a.id, "two")).data.item.hash).toBe(sha("two"));
    expect(await history(a.id, ["one", "two"])).toEqual([["two", "carl.private", t5, null], ["one", "Anna", t3, t5]]);
    expect((await asBen("GET", `${F}/items/${a.id}/content?version=${sha("one")}`)).bytes.toString()).toBe("one");
  });

  it("the inbox, and contents the family has already", async () => {
    const t0 = at(0);
    const a = await upload("scan.pdf", "one", { source: "inbox" });
    at(1);
    await asCarl("PUT", `${F}/upload?name=again.pdf&ifNew=1`, "one");
    expect(await history(a.id, ["one"])).toEqual([["one", "Anna", t0, null]]);
  });

  it("the assistant's notes are the user's, and it lists and brings back versions", async () => {
    allowDocuments(db, familyId, anna);
    const ctx = (extra: Partial<ToolContext> = {}) =>
      ({ lang: "en", db, familyId, userId: carl, now: () => now, knowledge: true, filesOnServer: true, ...extra }) as ToolContext;
    const run = (name: string, args: unknown, extra?: Partial<ToolContext>) =>
      // eslint-disable-next-line @typescript-eslint/no-explicit-any
      runTool(name, JSON.stringify(args), ctx(extra), new Set(Object.keys(TOOLS))) as Promise<any>;
    await asAnna("GET", `${F}/items/root`); // the app has opened the files
    const t0 = at(0);
    const note = await run("write_knowledge_notes", { ops: [{ op: "create", path: "Car.md", content: "one\n" }] });
    const id = note.result.notes[0].id;
    expect(await history(id, ["one\n"])).toEqual([["one\n", "carl.private", t0, null]]);
    const t1 = at(1);
    await run("write_knowledge_notes", { ops: [{ op: "update", path: "Car.md", content: "two\n" }] }, { userId: anna });
    expect(await history(id, ["one\n", "two\n"])).toEqual([["two\n", "Anna", t1, null], ["one\n", "carl.private", t0, t1]]);

    const list = await run("list_knowledge_files", { versions: "Car.md" });
    expect(list).toMatchObject({ ok: true, summary: "2 versions", result: { file: { id } } });
    expect(list.result.versions).toEqual([
      { version: sha("two\n"), current: true, written: expect.stringMatching(/^\d{4}-\d\d-\d\d \d\d:\d\d$/), by: "Anna", bytes: 4 },
      { version: sha("one\n"), replaced: expect.any(String), written: expect.any(String), by: "carl.private", bytes: 4 },
    ]);

    at(2);
    const ops = [{ op: "restore_version", item: "Car.md", version: sha("one\n") }];
    const back = await run("change_knowledge_files", { ops });
    expect(back).toMatchObject({ ok: true, summary: "Brought an earlier version of “Car.md” back" });
    expect((await history(id, ["one\n"]))[0].slice(0, 2)).toEqual(["one\n", "carl.private"]);
    const [step] = back.change.undo;
    expect((await asAnna(step.method, step.path, step.body)).status).toBe(200);
    expect((await history(id, ["two\n"]))[0].slice(0, 2)).toEqual(["two\n", "Anna"]);
    // The one it has: nothing to undo. One it never had, none, or a folder's: an error.
    expect((await run("change_knowledge_files", { ops: [{ ...ops[0], version: sha("two\n") }] })).change).toBeUndefined();
    for (const bad of [{ version: sha("nope") }, { version: undefined }, { item: "" }]) {
      expect((await run("change_knowledge_files", { ops: [{ ...ops[0], ...bad }] })).ok).toBe(false);
    }
    expect((await run("list_knowledge_files", { versions: "/" })).result.error).toBeDefined();

    // Reading is everyone's, bringing back an editor's, never an agent's.
    const viewer = { userId: db.select().from(users).where(eq(users.name, "Ben")).get()!.id };
    expect((await run("list_knowledge_files", { versions: id }, viewer)).ok).toBe(true);
    expect((await run("change_knowledge_files", { ops }, viewer)).result.error).toMatch(/only view/);
    expect((await run("change_knowledge_files", { ops }, { agent: true })).result.error).toMatch(/AI agent/);
  });

  it("isn't known of contents found again after a database was put back", async () => {
    const a = await upload("a.txt", "one");
    db.delete(kbNodes).where(eq(kbNodes.id, a.id)).run();
    expect(recoverContents(db, media.dir, now).recovered).toBe(1);
    const node = db.select().from(kbNodes).where(eq(kbNodes.hash, sha("one"))).get()!;
    expect(node).toMatchObject({ writtenById: null, writtenAt: null });
    expect(await history(node.id, ["one"])).toEqual([["one", null, null, null]]);
  });
});

describe("the history", () => {
  it("shows viewers only what they may see, and lets only editors bring a version back", async () => {
    const a = await upload("a.txt", "one");
    await put(asAnna, a.id, "one", "two");
    expect((await restore(asBen, a.id, "one")).status).toBe(403);
    expect(await history(a.id, ["one", "two"], asBen)).toHaveLength(2);
    await asAnna("POST", `/knowledge/documents/${a.documentId}/exclude`, { excluded: true });
    expect((await asBen("GET", `${F}/items/${a.id}/versions`)).status).toBe(404);
    expect((await asBen("GET", `${F}/items/${a.id}/content?version=${sha("one")}`)).status).toBe(404);
    expect(await history(a.id, ["one", "two"])).toHaveLength(2);
    expect((await asAnna("GET", `${F}/items/root/versions`)).status).toBe(400);
  });

  it("names nobody who left the family or whose account is gone, and keeps the versions", async () => {
    const a = await upload("a.txt", "one");
    const t1 = at(1);
    await put(asCarl, a.id, "one", "two");
    const t2 = at(2);
    await put(asCarl, a.id, "two", "three");
    removeMember(db, { id: anna }, familyId, carl);
    const nobody = [["three", null, t2, null], ["two", null, t1, t2], ["one", "Anna", NOW.toISOString(), t1]];
    expect(await history(a.id, ["one", "two", "three"])).toEqual(nobody);
    db.delete(users).where(eq(users.id, carl)).run();
    expect(db.select().from(kbNodes).where(eq(kbNodes.id, a.id)).get()).toMatchObject({ writtenById: null, writtenAt: new Date(t2) });
    expect(db.select().from(kbVersions).all()).toHaveLength(2);
    expect(await history(a.id, ["one", "two", "three"])).toEqual(nobody);
    expect(filesOnDisk(media.dir, familyId).blobs).toHaveLength(3);
  });
});

it("the migration leaves the author of what there is unknown, and forgets a deleted account", () => {
  const sqlite = new Database(":memory:");
  sqlite.pragma("foreign_keys = ON");
  applyMigrations(sqlite, (tag) => tag < "0046");
  sqlite.exec(`
    insert into users(id, name, email, created_at) values ('u', 'Anna', 'a@example.org', 1);
    insert into families(id, name, created_at, updated_at) values ('f', 'F', 1, 1);
    insert into kb_nodes(id, family_id, kind, name, name_key, hash, change, created_by_id, created_at, updated_at) values ('n', 'f', 'file', 'a', 'a', 'h2', 1, 'u', 1, 1);
    insert into kb_versions(node_id, family_id, hash, size, mtime, replaced_at) values ('n', 'f', 'h1', 3, 4, 5);`);
  applyMigrations(sqlite, (tag) => tag >= "0046");
  const rows = () => [
    sqlite.prepare("select hash, written_by_id, written_at from kb_nodes").get(),
    sqlite.prepare("select hash, size, mtime, replaced_at, written_by_id, written_at from kb_versions").get(),
  ];
  const unknown = { written_by_id: null, written_at: null };
  expect(rows()).toEqual([{ hash: "h2", ...unknown }, { hash: "h1", size: 3, mtime: 4, replaced_at: 5, ...unknown }]);
  sqlite.exec("update kb_nodes set written_by_id = 'u', written_at = 7; update kb_versions set written_by_id = 'u', written_at = 6; delete from users;");
  expect(rows()).toEqual([
    { hash: "h2", written_by_id: null, written_at: 7 },
    { hash: "h1", size: 3, mtime: 4, replaced_at: 5, written_by_id: null, written_at: 6 },
  ]);
  expect(sqlite.pragma("foreign_key_check")).toEqual([]);
});
