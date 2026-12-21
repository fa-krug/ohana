// Whose a document is (its people, PATCH /knowledge/documents/{id}) and the family's tags added to
// its list (POST /knowledge/tags), renamed or removed on every file (POST /knowledge/tags/rename |
// remove): who may, what they check, what
// follows (the list's filter, the values, the change feed, invites and leaving members) and the
// migration that made each card's person a document's first.

import Database from "better-sqlite3";
import { eq } from "drizzle-orm";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { Db } from "@/lib/db";
import { kbDocumentPeople, kbDocuments, kbNodes, kbTags } from "@/lib/db/schema";
import { createFamilyApi } from "@/lib/api/family-api";
import { handleDisabledModules } from "@/lib/api/disabled-modules";
import { createToken } from "@/lib/auth/tokens";
import { acceptInvite } from "@/lib/families/invites";
import { removeMember } from "@/lib/families/members";
import { addPerson } from "@/lib/families/people";
import { swapTag } from "@/lib/knowledge/files/store";
import { handleKnowledge } from "@/lib/knowledge/routes";
import { findKnowledgeValues } from "@/lib/knowledge/values";
import { applyMigrations, createTestDb } from "@/lib/test/db";
import { NOW, makeFamily, makeUser } from "@/lib/test/factories";
import { filesCaller, mediaFolder, sha } from "@/lib/test/files";
import { resetSettings } from "@/lib/settings/store";

const F = "/knowledge/files";

let db: Db;
let media: ReturnType<typeof mediaFolder>;
let editorId: string;
let viewerId: string;
let familyId: string;
let edit: ReturnType<typeof filesCaller>;
let view: ReturnType<typeof filesCaller>;
let folderId: string;

beforeEach(async () => {
  db = createTestDb();
  media = mediaFolder();
  editorId = makeUser(db, { name: "Anna" }).id;
  viewerId = makeUser(db, { name: "Ben" }).id;
  familyId = makeFamily(db, editorId, [{ userId: viewerId, role: "viewer" }]).id;
  edit = filesCaller(db, familyId, editorId);
  view = filesCaller(db, familyId, viewerId);
  folderId = (await edit("POST", "/knowledge/folder")).data.folder.id;
});

afterEach(() => {
  media.clean();
  resetSettings();
});

/** The same caller with an agent token of the family. */
function agent() {
  const handler = createFamilyApi([handleDisabledModules, handleKnowledge], { db, appUrl: "http://ohana.test", now: () => NOW });
  const token = createToken(db, { userId: editorId, kind: "api", familyId }, NOW).token;
  return async (method: string, path: string, body?: unknown) => {
    const res = await handler(
      new Request(`http://ohana.test/api/v1/families/${familyId}${path}`, {
        method,
        headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
        body: body === undefined ? undefined : JSON.stringify(body),
      }),
    );
    return { status: res.status, data: await res.json() };
  };
}

const query = (params: Record<string, string | number>) => new URLSearchParams(Object.entries(params).map(([k, v]) => [k, String(v)])).toString();

/** A file on the server with its tags; its item. */
async function upload(name: string, tags: string[] = [], content = name) {
  const res = await edit("PUT", `${F}/upload?${query({ name, hash: sha(content), tags: JSON.stringify(tags) })}`, content);
  expect(res.status).toBe(201);
  return res.data.item;
}

/** A document of the linked folder; its id. */
async function linked(path: string, tags: string[] = []) {
  const res = await edit("PUT", "/knowledge/documents", { folderId, path, size: 1, mtime: 1000, hash: sha(path), tags, pages: [`text of ${path}`] });
  expect(res.status).toBe(202);
  return res.data.id as string;
}

const row = (id: string) => db.select().from(kbDocuments).where(eq(kbDocuments.id, id)).get()!;
const entry = (nodeId: string) => db.select().from(kbDocuments).where(eq(kbDocuments.nodeId, nodeId)).get()!;
const peopleIds = async (id: string) => (await edit("GET", `/knowledge/documents/${id}`)).data.document.people.map((p: { id: string }) => p.id);
const listed = async (q: string) => (await edit("GET", `/knowledge/documents${q}`)).data.documents.map((d: { id: string }) => d.id);

describe("people: whose a document is", () => {
  it("an editor sets one or more, in order, without duplicates; the list finds each of them", async () => {
    const { person: leo } = addPerson(db, { id: editorId }, familyId, { name: "Leo" }, NOW);
    const id = await linked("Zeugnis.pdf");
    const other = await linked("Police.pdf");
    const later = new Date(NOW.getTime() + 60_000);
    const call = filesCaller(db, familyId, editorId, () => later);
    const res = await call("PATCH", `/knowledge/documents/${id}`, { people: [leo.id, editorId, leo.id] });
    expect(res.status).toBe(200);
    expect(res.data.document).toMatchObject({
      id,
      people: [
        { id: leo.id, name: "Leo", account: false },
        { id: editorId, name: "Anna", account: true },
      ],
      peopleEdited: true,
      person: { id: leo.id, name: "Leo", account: false },
      chunks: [],
      updatedAt: later.toISOString(),
    });
    expect(await listed(`?person=${editorId}`)).toEqual([id]);
    expect(await listed(`?person=${leo.id}`)).toEqual([id]);
    expect(await listed(`?person=${viewerId}`)).toEqual([]);
    // Another order, then nobody.
    await edit("PATCH", `/knowledge/documents/${id}`, { people: [editorId, leo.id] });
    expect(await peopleIds(id)).toEqual([editorId, leo.id]);
    expect((await edit("PATCH", `/knowledge/documents/${id}`, { people: [] })).data.document).toMatchObject({ people: [], person: null, peopleEdited: true });
    expect(await listed(`?person=${editorId}`)).toEqual([]);
    const plain = (await edit("GET", "/knowledge/documents")).data.documents.find((d: { id: string }) => d.id === other);
    expect(plain).toMatchObject({ people: [], peopleEdited: false, person: null });
  });

  it("peopleEdited: false (the assistant's undo) gives a new card its say again", async () => {
    const id = await linked("a.pdf");
    const res = await edit("PATCH", `/knowledge/documents/${id}`, { people: [viewerId], peopleEdited: false });
    expect(res.data.document).toMatchObject({ people: [{ id: viewerId }], peopleEdited: false });
    db.update(kbDocuments).set({ personUserId: editorId }).where(eq(kbDocuments.id, id)).run();
    expect(await peopleIds(id)).toEqual([editorId]);
    expect((await edit("PATCH", `/knowledge/documents/${id}`, { people: [], peopleEdited: "no" })).status).toBe(400);
  });

  it("checks the people, the document and who asks", async () => {
    const id = await linked("a.pdf");
    const otherFamily = makeFamily(db, editorId);
    const { person: theirs } = addPerson(db, { id: editorId }, otherFamily.id, { name: "Max" }, NOW);
    const stranger = makeUser(db, { name: "Zoe" });
    for (const body of [{}, { people: "x" }, { people: [1] }, { people: [stranger.id] }, { people: [theirs.id] }, { people: Array.from({ length: 21 }, (_, i) => `p${i}`) }]) {
      expect([body, (await edit("PATCH", `/knowledge/documents/${id}`, body)).status]).toEqual([body, 400]);
    }
    expect((await edit("PATCH", `/knowledge/documents/${id}`, { people: [stranger.id] })).data.error).toBe("Unknown member");
    expect((await edit("PATCH", "/knowledge/documents/nope", { people: [] })).status).toBe(404);
    expect((await filesCaller(db, otherFamily.id, editorId)("PATCH", `/knowledge/documents/${id}`, { people: [] })).status).toBe(404);
    expect((await view("PATCH", `/knowledge/documents/${id}`, { people: [viewerId] })).status).toBe(403);
    const byAgent = await agent()("PATCH", `/knowledge/documents/${id}`, { people: [viewerId] });
    expect(byAgent.status).toBe(403);
    expect(byAgent.data.error).toMatch(/AI agent/);
    expect(row(id).peopleEdited).toBe(false);
    // A file in the trash isn't there.
    const item = await upload("t.pdf");
    await edit("POST", `${F}/items/${item.id}/trash`);
    expect((await edit("PATCH", `/knowledge/documents/${entry(item.id).id}`, { people: [] })).status).toBe(404);
  });

  it("a file on the server's document too, and the devices hear of it (Finder shows the people)", async () => {
    const item = await upload("a.pdf");
    const before = db.select().from(kbNodes).where(eq(kbNodes.id, item.id)).get()!.change;
    await edit("PATCH", `/knowledge/documents/${entry(item.id).id}`, { people: [viewerId] });
    expect(await peopleIds(entry(item.id).id)).toEqual([viewerId]);
    expect(db.select().from(kbNodes).where(eq(kbNodes.id, item.id)).get()!.change).toBeGreaterThan(before);
    expect((await edit("GET", `${F}/items/${item.id}`)).data.item.people).toEqual([{ id: viewerId, name: "Ben" }]);
  });

  it("the card's person is the people until an editor sets them; a card reset keeps theirs", async () => {
    const auto = await linked("auto.pdf");
    const edited = await linked("edited.pdf");
    db.update(kbDocuments).set({ personUserId: editorId }).where(eq(kbDocuments.id, auto)).run();
    expect(await peopleIds(auto)).toEqual([editorId]);
    await edit("PATCH", `/knowledge/documents/${edited}`, { people: [viewerId, editorId] });
    // A new card's person changes only the one nobody edited.
    db.update(kbDocuments).set({ personUserId: viewerId }).run();
    expect(await peopleIds(auto)).toEqual([viewerId]);
    expect(await peopleIds(edited)).toEqual([viewerId, editorId]);
    // New text: the card goes, and with it the people nobody set.
    await edit("POST", `/knowledge/documents/${auto}/reindex`);
    await edit("POST", `/knowledge/documents/${edited}/reindex`);
    expect(await peopleIds(auto)).toEqual([]);
    expect(await peopleIds(edited)).toEqual([viewerId, editorId]);
    expect(row(edited)).toMatchObject({ personUserId: null, peopleEdited: true });
  });

  it("accepting a person's invite moves their documents to the account, leaving takes them off", async () => {
    const { person, invite } = addPerson(db, { id: editorId }, familyId, { name: "Leo", invite: "viewer" }, NOW);
    const card = await linked("card.pdf");
    const both = await linked("both.pdf");
    db.update(kbDocuments).set({ personPersonId: person.id }).where(eq(kbDocuments.id, card)).run();
    const leo = makeUser(db, { name: "Leo" });
    // Among them as the person and (left over from before) as the account: once afterwards.
    await edit("PATCH", `/knowledge/documents/${both}`, { people: [person.id, editorId] });
    db.insert(kbDocumentPeople).values({ documentId: both, userId: leo.id, position: 2 }).run();
    acceptInvite(db, leo.id, invite!.code, NOW);
    expect(await peopleIds(card)).toEqual([leo.id]);
    expect(row(card)).toMatchObject({ personUserId: leo.id, personPersonId: null });
    expect(await peopleIds(both)).toEqual([editorId, leo.id]);
    expect(await listed(`?person=${leo.id}`)).toEqual(expect.arrayContaining([card, both]));

    removeMember(db, { id: editorId }, familyId, leo.id);
    expect(await peopleIds(card)).toEqual([]);
    expect(await peopleIds(both)).toEqual([editorId]);
    expect(row(card).personUserId).toBeNull();
  });

  it("the values: of a document's people, named together", () => {
    const { person: leo } = addPerson(db, { id: editorId }, familyId, { name: "Leo" }, NOW);
    const values = JSON.stringify([{ name: "Hb", value: "13", unit: null, range: null, group: null, date: null, note: null, chunkId: 1, page: 1 }]);
    const doc = (id: string) => ({ id, familyId, folderId, path: `${id}.pdf`, name: `${id}.pdf`, hash: id, status: "ready", values, createdAt: NOW, updatedAt: NOW });
    db.insert(kbDocuments).values([doc("a"), doc("b")]).run();
    db.insert(kbDocumentPeople).values([
      { documentId: "a", personId: leo.id, position: 0 },
      { documentId: "a", userId: editorId, position: 1 },
    ]).run();
    const of = (personId?: string) => findKnowledgeValues(db, familyId, { personId }).map((v) => [v.documentId, v.person]);
    expect(of()).toEqual([["a", "Leo, Anna"], ["b", null]]);
    expect(of(editorId)).toEqual([["a", "Leo, Anna"]]);
    expect(of(viewerId)).toEqual([]);
  });
});

describe("tags: renamed and removed on every file", () => {
  it("swaps a tag in place, or merges it into one there already", () => {
    expect(swapTag(["a", "Steuer", "b"], "Steuer", "Steuern")).toEqual(["a", "Steuern", "b"]);
    expect(swapTag(["steuern", "Steuer"], "Steuer", "Steuern")).toEqual(["steuern"]);
    expect(swapTag(["steuer"], "steuer", "Steuer")).toEqual(["Steuer"]);
    expect(swapTag(["a", "Steuer"], "Steuer", null)).toEqual(["a"]);
  });

  it("renames on files, in the trash too, follows into their documents and tells the devices", async () => {
    const a = await upload("a.pdf", ["Steuer", "2025"]);
    const b = await upload("b.pdf", ["2025", "steuern", "Steuer"]);
    const c = await upload("c.pdf", ["steuer"]);
    const t = await upload("t.pdf", ["Steuer"]);
    await edit("POST", `${F}/items/${t.id}/trash`);
    const kept = await linked("old.pdf", ["Steuer"]);
    await linked("other.pdf", ["2025"]);
    const out = await linked("out.pdf", ["Steuer"]);
    await edit("POST", `/knowledge/documents/${out}/exclude`, { excluded: true });
    const anchor = (await edit("GET", `${F}/anchor`)).data.anchor;

    const res = await edit("POST", "/knowledge/tags/rename", { from: "Steuer", to: "  Steuern " });
    expect(res.status).toBe(200);
    expect(res.data).toEqual({
      tags: [
        { tag: "2025", count: 3 },
        { tag: "Steuer", count: 1 },
        { tag: "Steuern", count: 1 },
        { tag: "steuer", count: 1 },
        { tag: "steuern", count: 1 },
      ],
      changed: 3,
      kept: 1,
    });
    expect((await edit("GET", `${F}/items/${a.id}`)).data.item.tags).toEqual(["Steuern", "2025"]);
    expect((await edit("GET", `${F}/items/${b.id}`)).data.item.tags).toEqual(["2025", "steuern"]);
    expect((await edit("GET", `${F}/items/${c.id}`)).data.item.tags).toEqual(["steuer"]);
    expect(JSON.parse(entry(a.id).tags)).toEqual(["Steuern", "2025"]);
    expect(JSON.parse(entry(t.id).tags)).toEqual(["Steuern"]);
    expect(JSON.parse(row(kept).tags)).toEqual(["Steuer"]);
    const changes = (await edit("GET", `${F}/changes?since=${encodeURIComponent(anchor)}`)).data;
    expect(changes.items.map((i: { id: string }) => i.id).sort()).toEqual([a.id, b.id, t.id].sort());
    expect((await edit("GET", "/knowledge/documents?tag=Steuern")).data.documents.map((d: { name: string }) => d.name)).toEqual(["a.pdf"]);
    // Nothing carries it any more: nothing changes.
    expect((await edit("POST", "/knowledge/tags/rename", { from: "Steuer", to: "X" })).data).toMatchObject({ changed: 0, kept: 1 });
    expect((await edit("GET", `${F}/changes?since=${encodeURIComponent(changes.anchor)}`)).data.items).toEqual([]);
  });

  it("removes a tag from every file", async () => {
    const a = await upload("a.pdf", ["Alt", "Neu"]);
    const b = await upload("b.pdf", ["Alt"]);
    await upload("c.pdf", ["Neu"]);
    const res = await edit("POST", "/knowledge/tags/remove", { tag: "Alt" });
    expect(res.data).toEqual({ tags: [{ tag: "Neu", count: 2 }], changed: 2, kept: 0 });
    expect((await edit("GET", `${F}/items/${a.id}`)).data.item.tags).toEqual(["Neu"]);
    expect(JSON.parse(entry(b.id).tags)).toEqual([]);
  });

  it("checks the body and who asks", async () => {
    await upload("a.pdf", ["Alt"]);
    for (const [path, body] of [
      ["rename", {}],
      ["rename", { from: "Alt" }],
      ["rename", { from: "Alt", to: "  " }],
      ["rename", { from: 1, to: "Neu" }],
      ["rename", { from: "", to: "Neu" }],
      ["remove", {}],
      ["remove", { tag: ["Alt"] }],
    ] as const) {
      expect([path, body, (await edit("POST", `/knowledge/tags/${path}`, body)).status]).toEqual([path, body, 400]);
    }
    expect((await view("POST", "/knowledge/tags/remove", { tag: "Alt" })).status).toBe(403);
    const byAgent = await agent()("POST", "/knowledge/tags/rename", { from: "Alt", to: "Neu" });
    expect(byAgent.status).toBe(403);
    expect(byAgent.data.error).toMatch(/AI agent/);
    expect((await agent()("GET", "/knowledge/tags")).status).toBe(200);
    expect((await edit("GET", "/knowledge/tags/rename")).status).toBe(405);
    expect((await edit("POST", "/knowledge/tags/nope", {})).status).toBe(404);
    expect((await edit("GET", "/knowledge/tags")).data.tags).toEqual([{ tag: "Alt", count: 1 }]);
  });
});

describe("tags: the family's list, before any file has them", () => {
  const listed = async () => (await edit("GET", "/knowledge/tags")).data.tags;
  const entries = () => db.select({ name: kbTags.name, key: kbTags.nameKey }).from(kbTags).orderBy(kbTags.name).all();

  it("adds a tag, listed with 0 after the used ones; once, case ignored", async () => {
    await upload("a.pdf", ["Auto", "2025"]);
    await upload("b.pdf", ["Auto"]);
    const added = await edit("POST", "/knowledge/tags", { tag: "  Steuern " });
    expect(added.status).toBe(201);
    expect(added.data).toEqual({
      tags: [
        { tag: "Auto", count: 2 },
        { tag: "2025", count: 1 },
        { tag: "Steuern", count: 0 },
      ],
    });
    expect((await edit("POST", "/knowledge/tags", { tag: "Bank" })).status).toBe(201);
    // There already: on the list or on a file, whatever the case.
    for (const tag of ["steuern", "STEUERN", "auto", "Auto"]) {
      const res = await edit("POST", "/knowledge/tags", { tag });
      expect([tag, res.status]).toEqual([tag, 200]);
      expect(res.data.tags).toEqual(await listed());
    }
    expect(entries()).toEqual([
      { name: "Bank", key: "bank" },
      { name: "Steuern", key: "steuern" },
    ]);
    expect((await listed()).map((t: { tag: string }) => t.tag)).toEqual(["Auto", "2025", "Bank", "Steuern"]);
    // A viewer sees them too.
    expect((await view("GET", "/knowledge/tags")).data.tags).toEqual(await listed());
  });

  it("a tag on the list a file gets is listed once, as the files spell it", async () => {
    await edit("POST", "/knowledge/tags", { tag: "steuer" });
    const a = await upload("a.pdf", ["Steuer"]);
    expect(await listed()).toEqual([{ tag: "Steuer", count: 1 }]);
    // Only in the trash or left out: not used, so the list's entry shows again.
    await edit("POST", `${F}/items/${a.id}/trash`);
    expect(await listed()).toEqual([{ tag: "steuer", count: 0 }]);
    await edit("POST", `${F}/items/${a.id}/restore`);
    await edit("POST", `/knowledge/documents/${entry(a.id).id}/exclude`, { excluded: true });
    expect(await listed()).toEqual([{ tag: "steuer", count: 0 }]);
  });

  it("checks the tag and who asks", async () => {
    for (const body of [{}, { tag: "" }, { tag: "   " }, { tag: 1 }, { tag: ["a"] }, { tag: "x".repeat(101) }]) {
      expect([body, (await edit("POST", "/knowledge/tags", body)).status]).toEqual([body, 400]);
    }
    expect((await edit("POST", "/knowledge/tags", { tag: "x".repeat(100) })).status).toBe(201);
    expect((await view("POST", "/knowledge/tags", { tag: "Neu" })).status).toBe(403);
    const byAgent = await agent()("POST", "/knowledge/tags", { tag: "Neu" });
    expect(byAgent.status).toBe(403);
    expect(byAgent.data.error).toMatch(/AI agent/);
    expect((await edit("DELETE", "/knowledge/tags")).status).toBe(405);
    expect(entries()).toHaveLength(1);
  });

  it("one only on the list is renamed and removed there", async () => {
    await edit("POST", "/knowledge/tags", { tag: "Alt" });
    expect((await edit("POST", "/knowledge/tags/rename", { from: "Alt", to: "Neu" })).data).toEqual({ tags: [{ tag: "Neu", count: 0 }], changed: 0, kept: 0 });
    expect(entries()).toEqual([{ name: "Neu", key: "neu" }]);
    // Only its case.
    await edit("POST", "/knowledge/tags/rename", { from: "Neu", to: "NEU" });
    expect(entries()).toEqual([{ name: "NEU", key: "neu" }]);
    // Onto one on the list already: merged.
    await edit("POST", "/knowledge/tags", { tag: "Ziel" });
    expect((await edit("POST", "/knowledge/tags/rename", { from: "NEU", to: "ziel" })).data).toEqual({ tags: [{ tag: "Ziel", count: 0 }], changed: 0, kept: 0 });
    expect(entries()).toEqual([{ name: "Ziel", key: "ziel" }]);
    expect((await edit("POST", "/knowledge/tags/remove", { tag: "Ziel" })).data).toEqual({ tags: [], changed: 0, kept: 0 });
    expect(entries()).toEqual([]);
  });

  it("renaming or removing a used tag takes its entry on the list along", async () => {
    const a = await upload("a.pdf", ["Steuer"]);
    await edit("POST", "/knowledge/tags", { tag: "steuer" }); // has it: not added
    db.insert(kbTags).values({ id: "t1", familyId, name: "steuer", nameKey: "steuer", createdAt: NOW }).run();
    await edit("POST", "/knowledge/tags", { tag: "Bank" });
    const res = await edit("POST", "/knowledge/tags/rename", { from: "Steuer", to: "Steuern" });
    expect(res.data).toEqual({ tags: [{ tag: "Steuern", count: 1 }, { tag: "Bank", count: 0 }], changed: 1, kept: 0 });
    expect(entries()).toEqual([
      { name: "Bank", key: "bank" },
      { name: "Steuern", key: "steuern" },
    ]);
    expect((await edit("GET", `${F}/items/${a.id}`)).data.item.tags).toEqual(["Steuern"]);
    expect((await edit("POST", "/knowledge/tags/remove", { tag: "Steuern" })).data).toEqual({ tags: [{ tag: "Bank", count: 0 }], changed: 1, kept: 0 });
    expect(entries()).toEqual([{ name: "Bank", key: "bank" }]);
  });

  it("a file in the trash takes new tags, nothing else", async () => {
    const a = await upload("a.pdf", ["Alt"]);
    await edit("POST", `${F}/items/${a.id}/trash`);
    const res = await edit("PATCH", `${F}/items/${a.id}`, { tags: ["Neu"] });
    expect(res.status).toBe(200);
    expect(res.data.item).toMatchObject({ tags: ["Neu"], trashed: true });
    expect(JSON.parse(entry(a.id).tags)).toEqual(["Neu"]);
    expect((await edit("PATCH", `${F}/items/${a.id}`, { tags: ["X"], name: "b.pdf" })).status).toBe(409);
    expect((await edit("PATCH", `${F}/items/${a.id}`, { reviewed: true })).status).toBe(409);
  });
});

it("the migration makes each card's person a document's first", () => {
  const sqlite = new Database(":memory:");
  sqlite.pragma("foreign_keys = ON");
  applyMigrations(sqlite, (tag) => tag < "0050");
  sqlite.exec(`
    insert into families(id, name, created_at, updated_at) values ('f', 'F', 1, 1);
    insert into users(id, email, created_at) values ('u', 'u@x', 1);
    insert into family_people(id, family_id, name, created_at) values ('p', 'f', 'Leo', 1);
    insert into kb_folders(id, family_id, created_at) values ('k', 'f', 1);
    insert into kb_documents(id, family_id, folder_id, path, name, hash, status, person_user_id, created_at, updated_at) values ('a', 'f', 'k', 'a.pdf', 'a.pdf', 'h', 'ready', 'u', 1, 1);
    insert into kb_documents(id, family_id, folder_id, path, name, hash, status, person_person_id, created_at, updated_at) values ('b', 'f', 'k', 'b.pdf', 'b.pdf', 'h', 'ready', 'p', 1, 1);
    insert into kb_documents(id, family_id, folder_id, path, name, hash, status, created_at, updated_at) values ('c', 'f', 'k', 'c.pdf', 'c.pdf', 'h', 'ready', 1, 1);`);
  applyMigrations(sqlite, (tag) => tag >= "0050");
  expect(sqlite.prepare("select document_id, user_id, person_id, position from kb_document_people order by document_id").all()).toEqual([
    { document_id: "a", user_id: "u", person_id: null, position: 0 },
    { document_id: "b", user_id: null, person_id: "p", position: 0 },
  ]);
  expect(sqlite.prepare("select people_edited from kb_documents").pluck().all()).toEqual([0, 0, 0]);
  expect(sqlite.pragma("foreign_key_check")).toEqual([]);
});
