// A file's people as the devices see them: `people` on every item, the change feed telling of every
// change to them (the triggers of drizzle/0052_file_people.sql: set by an editor, by a card, renamed,
// moved by an invite, gone with a member), and Finder's tags coming back (PATCH …/items/{id}
// `finderTags`, lib/knowledge/files/finder-tags.ts).

import { eq } from "drizzle-orm";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { Db } from "@/lib/db";
import { kbDocumentPeople, kbDocuments, kbFilesState, kbNodes, users } from "@/lib/db/schema";
import { acceptInvite } from "@/lib/families/invites";
import { removeMember } from "@/lib/families/members";
import { addPerson, removePerson, updatePerson } from "@/lib/families/people";
import { setDocumentPeople } from "@/lib/knowledge/documents";
import { splitFinderTags } from "@/lib/knowledge/files/finder-tags";
import { createTestDb } from "@/lib/test/db";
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

beforeEach(() => {
  db = createTestDb();
  media = mediaFolder();
  editorId = makeUser(db, { name: "Anna" }).id;
  viewerId = makeUser(db, { name: "Ben" }).id;
  familyId = makeFamily(db, editorId, [{ userId: viewerId, role: "viewer" }]).id;
  edit = filesCaller(db, familyId, editorId);
  view = filesCaller(db, familyId, viewerId);
});

afterEach(() => {
  media.clean();
  resetSettings();
});

async function upload(name: string, tags: string[] = []) {
  const q = new URLSearchParams({ name, hash: sha(name), tags: JSON.stringify(tags) });
  const res = await edit("PUT", `${F}/upload?${q}`, name);
  expect(res.status).toBe(201);
  return res.data.item;
}

const docOf = (nodeId: string) => db.select().from(kbDocuments).where(eq(kbDocuments.nodeId, nodeId)).get()!;
const changeOf = (nodeId: string) => db.select().from(kbNodes).where(eq(kbNodes.id, nodeId)).get()!.change;
const counter = () => db.select().from(kbFilesState).where(eq(kbFilesState.familyId, familyId)).get()!.change;
const anchor = async () => (await edit("GET", `${F}/anchor`)).data.anchor as string;
const changed = async (since: string) =>
  (await edit("GET", `${F}/changes?since=${encodeURIComponent(since)}`)).data.items.map((i: { id: string }) => i.id).sort();
const itemPeople = async (id: string) => (await edit("GET", `${F}/items/${id}`)).data.item.people;

describe("splitFinderTags", () => {
  const anna = { id: "u-anna", name: "Anna" };
  const ben = { id: "u-ben", name: "Ben" };
  const leo = { id: "p-leo", name: "Leo" };
  const members = [anna, ben, leo];

  it("keeps what's unchanged", () => {
    expect(splitFinderTags(["Steuer", "Anna"], ["Steuer"], [anna], members)).toEqual({ tags: ["Steuer"], people: ["u-anna"] });
    expect(splitFinderTags([], [], [], members)).toEqual({ tags: [], people: [] });
  });

  it("a member's name adds them, a person's name gone takes them off", () => {
    expect(splitFinderTags(["Steuer", "Anna", "Ben"], ["Steuer"], [anna], members)).toEqual({ tags: ["Steuer"], people: ["u-anna", "u-ben"] });
    expect(splitFinderTags(["Steuer"], ["Steuer"], [anna, ben], members)).toEqual({ tags: ["Steuer"], people: [] });
    expect(splitFinderTags(["Ben", "Steuer"], ["Steuer"], [anna, ben], members)).toEqual({ tags: ["Steuer"], people: ["u-ben"] });
  });

  it("people keep their order, those added follow in Finder's", () => {
    expect(splitFinderTags(["Leo", "Ben", "Anna"], [], [ben, anna], members)).toEqual({ tags: [], people: ["u-ben", "u-anna", "p-leo"] });
  });

  it("an unknown name is a new tag, in Finder's order", () => {
    expect(splitFinderTags(["Neu", "Steuer", "Zahnarzt"], ["Steuer"], [], members)).toEqual({ tags: ["Neu", "Steuer", "Zahnarzt"], people: [] });
  });

  it("case and spacing: a tag's case may change, a person stays a person, a member is found", () => {
    expect(splitFinderTags(["steuer"], ["Steuer"], [], members)).toEqual({ tags: ["steuer"], people: [] });
    expect(splitFinderTags(["ANNA"], [], [anna], members)).toEqual({ tags: [], people: ["u-anna"] });
    expect(splitFinderTags(["  ben "], [], [], members)).toEqual({ tags: [], people: ["u-ben"] });
    expect(splitFinderTags(["Ben", "ben"], [], [], members)).toEqual({ tags: [], people: ["u-ben"] });
    // NFC: a decomposed "é" is the same name.
    const rene = { id: "p-rene", name: "René" };
    expect(splitFinderTags(["Rene\u0301"], [], [], [rene])).toEqual({ tags: [], people: ["p-rene"] });
  });

  it("a tag that is a person's name too: both stay, or both go", () => {
    expect(splitFinderTags(["Anna"], ["Anna"], [anna], members)).toEqual({ tags: ["Anna"], people: ["u-anna"] });
    expect(splitFinderTags([], ["Anna"], [anna], members)).toEqual({ tags: [], people: [] });
    // A tag of a member's name stays a tag: it doesn't make them one of the people.
    expect(splitFinderTags(["Ben"], ["Ben"], [], members)).toEqual({ tags: ["Ben"], people: [] });
  });

  it("two members of one name: the first; one of them among the people: kept, nobody added", () => {
    const ben2 = { id: "p-ben", name: "Ben" };
    expect(splitFinderTags(["Ben"], [], [], [anna, ben, ben2])).toEqual({ tags: [], people: ["u-ben"] });
    expect(splitFinderTags(["Ben"], [], [ben2], [anna, ben, ben2])).toEqual({ tags: [], people: ["p-ben"] });
  });

  it("at most 20 people", () => {
    const many = Array.from({ length: 25 }, (_, i) => ({ id: `m${i}`, name: `M${i}` }));
    expect(splitFinderTags(many.map((m) => m.name), [], [], many).people).toHaveLength(20);
  });
});

describe("people on the items", () => {
  it("each file with its document's people in order, by the family's names; [] for the root and without any", async () => {
    const a = await upload("a.pdf");
    const b = await upload("b.pdf");
    const { person: leo } = addPerson(db, { id: editorId }, familyId, { name: "Leo" }, NOW);
    setDocumentPeople(db, familyId, docOf(a.id).id, [leo.id, viewerId], NOW);
    expect(await itemPeople(a.id)).toEqual([
      { id: leo.id, name: "Leo" },
      { id: viewerId, name: "Ben" },
    ]);
    expect(await itemPeople(b.id)).toEqual([]);
    expect(await itemPeople("root")).toEqual([]);
    const children = (await view("GET", `${F}/items/root/children`)).data.items;
    expect(children.map((i: { people: unknown }) => i.people)).toEqual([[{ id: leo.id, name: "Leo" }, { id: viewerId, name: "Ben" }], []]);
    // Someone not in the family (any more) isn't shown.
    const stranger = makeUser(db, { name: "Zoe" });
    db.insert(kbDocumentPeople).values({ documentId: docOf(b.id).id, userId: stranger.id, position: 0 }).run();
    expect(await itemPeople(b.id)).toEqual([]);
    // An account without a name: its email's first part.
    db.update(users).set({ name: "", email: "benny@x.test" }).where(eq(users.id, viewerId)).run();
    expect(await itemPeople(a.id)).toEqual([
      { id: leo.id, name: "Leo" },
      { id: viewerId, name: "benny" },
    ]);
  });
});

describe("the change feed hears of people", () => {
  it("set by an editor: each file once in the feed, every node with a number of its own", async () => {
    const a = await upload("a.pdf");
    const b = await upload("b.pdf");
    const c = await upload("c.pdf");
    const since = await anchor();
    const before = counter();
    await edit("PATCH", `/knowledge/documents/${docOf(a.id).id}`, { people: [viewerId, editorId] });
    await edit("PATCH", `/knowledge/documents/${docOf(b.id).id}`, { people: [viewerId] });
    expect(await changed(since)).toEqual([a.id, b.id].sort());
    // a: two rows in, b: one: three numbers, the last row's the file's.
    expect(counter()).toBe(before + 3);
    expect(changeOf(b.id)).toBe(counter());
    const numbers = [a.id, b.id, c.id].map(changeOf);
    expect(new Set(numbers).size).toBe(3);
    // Paged one at a time, nothing is lost.
    const first = (await edit("GET", `${F}/changes?since=${encodeURIComponent(since)}&limit=1`)).data;
    expect(first.more).toBe(true);
    const second = (await edit("GET", `${F}/changes?since=${encodeURIComponent(first.anchor)}&limit=1`)).data;
    expect([...first.items, ...second.items].map((i: { id: string }) => i.id).sort()).toEqual([a.id, b.id].sort());
    expect(second.items[0].people).toEqual([{ id: viewerId, name: "Ben" }]);
  });

  it("set by a card (the trigger of 0050), and taken by a card reset", async () => {
    const a = await upload("a.pdf");
    const since = await anchor();
    db.update(kbDocuments).set({ personUserId: viewerId }).where(eq(kbDocuments.id, docOf(a.id).id)).run();
    expect(await changed(since)).toEqual([a.id]);
    expect(await itemPeople(a.id)).toEqual([{ id: viewerId, name: "Ben" }]);
    const again = await anchor();
    db.update(kbDocuments).set({ personUserId: null }).where(eq(kbDocuments.id, docOf(a.id).id)).run();
    expect(await changed(again)).toEqual([a.id]);
  });

  it("the same people again tell nothing: a card writing its person anew, an editor saving them unchanged", async () => {
    const a = await upload("a.pdf");
    const doc = docOf(a.id).id;
    db.update(kbDocuments).set({ personUserId: viewerId }).where(eq(kbDocuments.id, doc)).run();
    const before = counter();
    db.update(kbDocuments).set({ personUserId: viewerId, personPersonId: null }).where(eq(kbDocuments.id, doc)).run();
    expect(counter()).toBe(before);
    setDocumentPeople(db, familyId, doc, [viewerId], NOW);
    expect(counter()).toBe(before);
    expect(await itemPeople(a.id)).toEqual([{ id: viewerId, name: "Ben" }]);
    // Another person does.
    setDocumentPeople(db, familyId, doc, [editorId], NOW);
    expect(counter()).toBe(before + 2);
  });

  it("renamed: a person, an account (its name or, without one, its email)", async () => {
    const a = await upload("a.pdf");
    const b = await upload("b.pdf");
    await upload("c.pdf");
    const { person: leo } = addPerson(db, { id: editorId }, familyId, { name: "Leo" }, NOW);
    setDocumentPeople(db, familyId, docOf(a.id).id, [leo.id], NOW);
    setDocumentPeople(db, familyId, docOf(b.id).id, [viewerId, leo.id], NOW);

    let since = await anchor();
    updatePerson(db, { id: editorId }, familyId, leo.id, { name: "Leon", birthday: null }, NOW);
    expect(await changed(since)).toEqual([a.id, b.id].sort());
    expect(await itemPeople(a.id)).toEqual([{ id: leo.id, name: "Leon" }]);
    // The same name again (a birthday changed): nothing.
    since = await anchor();
    updatePerson(db, { id: editorId }, familyId, leo.id, { name: "Leon", birthday: "2020-01-01" }, NOW);
    expect(await changed(since)).toEqual([]);

    since = await anchor();
    db.update(users).set({ name: "Benjamin" }).where(eq(users.id, viewerId)).run();
    expect(await changed(since)).toEqual([b.id]);
    since = await anchor();
    db.update(users).set({ email: "b@x.test" }).where(eq(users.id, viewerId)).run();
    expect(await changed(since)).toEqual([b.id]);
    since = await anchor();
    db.update(users).set({ preferredLanguage: "de" }).where(eq(users.id, viewerId)).run();
    expect(await changed(since)).toEqual([]);
  });

  it("an invite accepted moves a person to the account; a member who leaves and a person removed go", async () => {
    const a = await upload("a.pdf");
    const b = await upload("b.pdf");
    const { person, invite } = addPerson(db, { id: editorId }, familyId, { name: "Leo", invite: "viewer" }, NOW);
    const { person: mia } = addPerson(db, { id: editorId }, familyId, { name: "Mia" }, NOW);
    setDocumentPeople(db, familyId, docOf(a.id).id, [person.id], NOW);
    setDocumentPeople(db, familyId, docOf(b.id).id, [mia.id], NOW);

    let since = await anchor();
    const leo = makeUser(db);
    acceptInvite(db, leo.id, invite!.code, NOW);
    expect(await changed(since)).toEqual([a.id]);
    expect(await itemPeople(a.id)).toEqual([{ id: leo.id, name: "Leo" }]);

    since = await anchor();
    removeMember(db, { id: editorId }, familyId, leo.id);
    expect(await changed(since)).toEqual([a.id]);
    expect(await itemPeople(a.id)).toEqual([]);

    // A person deleted: their rows go by the foreign key's cascade, which fires the trigger too.
    since = await anchor();
    removePerson(db, { id: editorId }, familyId, mia.id);
    expect(await changed(since)).toEqual([b.id]);
    expect(await itemPeople(b.id)).toEqual([]);
  });

  it("a linked folder's document and a file deleted for good change nothing else", async () => {
    const a = await upload("a.pdf");
    setDocumentPeople(db, familyId, docOf(a.id).id, [viewerId], NOW);
    // The file deleted for good: its document and people go along; one tombstone, nothing in the way.
    await edit("POST", `${F}/items/${a.id}/trash`);
    const since = await anchor();
    expect((await edit("DELETE", `${F}/items/${a.id}`)).status).toBe(200);
    expect(db.select().from(kbDocumentPeople).all()).toEqual([]);
    const feed = (await edit("GET", `${F}/changes?since=${encodeURIComponent(since)}`)).data;
    expect(feed).toMatchObject({ items: [], deleted: [a.id] });

    const folderId = (await edit("POST", "/knowledge/folder")).data.folder.id;
    const res = await edit("PUT", "/knowledge/documents", { folderId, path: "x.pdf", size: 1, mtime: 1, hash: sha("x"), tags: [], pages: ["x"] });
    const before = counter();
    setDocumentPeople(db, familyId, res.data.id, [viewerId], NOW);
    expect(counter()).toBe(before);
  });
});

describe("PATCH finderTags", () => {
  const patch = (id: string, body: unknown, as = edit) => as("PATCH", `${F}/items/${id}`, body);

  it("splits Finder's list into tags and people", async () => {
    const a = await upload("a.pdf", ["Steuer"]);
    const { person: leo } = addPerson(db, { id: editorId }, familyId, { name: "Leo" }, NOW);
    const since = await anchor();

    let res = await patch(a.id, { finderTags: ["Steuer", "leo", "Ben", "Neu"] });
    expect(res.status).toBe(200);
    expect(res.data.item).toMatchObject({
      tags: ["Steuer", "Neu"],
      people: [
        { id: leo.id, name: "Leo" },
        { id: viewerId, name: "Ben" },
      ],
    });
    expect(docOf(a.id)).toMatchObject({ peopleEdited: true, tags: JSON.stringify(["Steuer", "Neu"]) });
    expect(await changed(since)).toEqual([a.id]);
    expect(res.data.item.version).toBe(String(changeOf(a.id)));

    // Leo taken off, a tag's case changed, the rest as it was.
    res = await patch(a.id, { finderTags: ["steuer", "Ben", "Neu"] });
    expect(res.data.item).toMatchObject({ tags: ["steuer", "Neu"], people: [{ id: viewerId, name: "Ben" }] });

    // The same list again: nothing changes, not even the version.
    const version = res.data.item.version;
    res = await patch(a.id, { finderTags: ["steuer", "Ben", "Neu"] });
    expect(res.data.item.version).toBe(version);

    // Everything off.
    res = await patch(a.id, { finderTags: [] });
    expect(res.data.item).toMatchObject({ tags: [], people: [] });
  });

  it("with the other fields; a file without a document takes them all as tags", async () => {
    const a = await upload("a.pdf");
    const res = await patch(a.id, { name: "b.pdf", finderTags: ["Ben"] });
    expect(res.data.item).toMatchObject({ name: "b.pdf", tags: [], people: [{ id: viewerId, name: "Ben" }] });
    db.delete(kbDocuments).where(eq(kbDocuments.nodeId, a.id)).run();
    expect((await patch(a.id, { finderTags: ["Ben", "X"] })).data.item).toMatchObject({ tags: ["Ben", "X"], people: [] });
  });

  it("in the trash: the tags only", async () => {
    const a = await upload("a.pdf", ["Alt"]);
    setDocumentPeople(db, familyId, docOf(a.id).id, [viewerId], NOW);
    await edit("POST", `${F}/items/${a.id}/trash`);
    const res = await patch(a.id, { finderTags: ["Neu", "Anna"] });
    expect(res.status).toBe(200);
    expect(res.data.item).toMatchObject({ tags: ["Neu"], people: [{ id: viewerId, name: "Ben" }] });
  });

  it("checks the body and who asks", async () => {
    const a = await upload("a.pdf");
    for (const body of [{ finderTags: "x" }, { finderTags: [1] }, { finderTags: ["a"], tags: ["a"] }]) {
      expect([body, (await patch(a.id, body)).status]).toEqual([body, 400]);
    }
    const tooMany = Array.from({ length: 51 }, (_, i) => `t${i}`);
    expect((await patch(a.id, { finderTags: tooMany })).status).toBe(400);
    expect((await patch("root", { finderTags: ["x"] })).status).toBe(400);
    expect((await patch(a.id, { finderTags: ["Ben"] }, view)).status).toBe(403);
    expect(await itemPeople(a.id)).toEqual([]);
  });
});

describe("upload finderTags", () => {
  const put = (name: string, params: Record<string, string>, body = name) =>
    edit("PUT", `${F}/upload?${new URLSearchParams({ name, hash: sha(body), ...params })}`, body);

  it("a member's name makes them one of the new file's people, the rest are tags", async () => {
    const { person: leo } = addPerson(db, { id: editorId }, familyId, { name: "Leo" }, NOW);
    const since = await anchor();
    const res = await put("a.pdf", { finderTags: JSON.stringify(["Steuer", "leo", " Ben ", "Neu"]) });
    expect(res.status).toBe(201);
    expect(res.data.item).toMatchObject({
      tags: ["Steuer", "Neu"],
      people: [
        { id: leo.id, name: "Leo" },
        { id: viewerId, name: "Ben" },
      ],
    });
    expect(docOf(res.data.item.id)).toMatchObject({ peopleEdited: true, tags: JSON.stringify(["Steuer", "Neu"]) });
    expect(await changed(since)).toEqual([res.data.item.id]);
    expect(res.data.item.version).toBe(String(changeOf(res.data.item.id)));
  });

  it("wins over tags; unknown names are tags; no member named: the people aren't touched", async () => {
    const res = await put("a.pdf", { tags: JSON.stringify(["Ben", "Zahnarzt"]), finderTags: JSON.stringify(["Ben", "Zahnarzt"]) });
    expect(res.data.item).toMatchObject({ tags: ["Zahnarzt"], people: [{ id: viewerId, name: "Ben" }] });

    const b = await put("b.pdf", { tags: JSON.stringify(["X"]), finderTags: JSON.stringify(["Zahnarzt", "Zoe"]) });
    expect(b.data.item).toMatchObject({ tags: ["Zahnarzt", "Zoe"], people: [] });
    expect(docOf(b.data.item.id).peopleEdited).toBe(false);
    // The card may still guess the person.
    db.update(kbDocuments).set({ personUserId: viewerId }).where(eq(kbDocuments.id, docOf(b.data.item.id).id)).run();
    expect(await itemPeople(b.data.item.id)).toEqual([{ id: viewerId, name: "Ben" }]);
  });

  it("peopleEdited: exactly those named, also nobody, whatever the card says later", async () => {
    const guess = (id: string) =>
      db.update(kbDocuments).set({ personUserId: viewerId }).where(eq(kbDocuments.id, docOf(id).id)).run();
    const nobody = (await put("a.pdf", { peopleEdited: "1", finderTags: JSON.stringify(["Post"]) })).data.item;
    const bare = (await put("b.pdf", { peopleEdited: "1" })).data.item;
    const anna = (await put("c.pdf", { peopleEdited: "1", finderTags: JSON.stringify(["Anna"]) })).data.item;
    for (const item of [nobody, bare, anna]) {
      expect(docOf(item.id).peopleEdited).toBe(true);
      guess(item.id);
    }
    expect(nobody).toMatchObject({ tags: ["Post"], people: [] });
    expect(await itemPeople(nobody.id)).toEqual([]);
    expect(await itemPeople(bare.id)).toEqual([]);
    expect(await itemPeople(anna.id)).toEqual([{ id: editorId, name: "Anna" }]);
    // A duplicate stays as it is.
    const res = await put("d.pdf", { ifNew: "1", peopleEdited: "1" }, "c.pdf");
    expect(res.data).toMatchObject({ duplicate: true, item: { people: [{ id: editorId, name: "Anna" }] } });
  });

  it("a duplicate changes nothing on the file there", async () => {
    const first = await put("a.pdf", { finderTags: JSON.stringify(["Alt"]) }, "same");
    const version = first.data.item.version;
    const res = await put("b.pdf", { ifNew: "1", finderTags: JSON.stringify(["Neu", "Ben"]) }, "same");
    expect(res.status).toBe(200);
    expect(res.data).toMatchObject({ duplicate: true, item: { id: first.data.item.id, tags: ["Alt"], people: [], version } });
    expect(docOf(first.data.item.id).peopleEdited).toBe(false);
  });

  it("a linked folder's document taken over keeps its people, the named ones follow", async () => {
    const folderId = (await edit("POST", "/knowledge/folder")).data.folder.id;
    const doc = await edit("PUT", "/knowledge/documents", { folderId, path: "x.pdf", size: 1, mtime: 1, hash: sha("x"), tags: [], pages: ["x"] });
    setDocumentPeople(db, familyId, doc.data.id, [viewerId], NOW);
    const res = await put("x.pdf", { source: "folder", finderTags: JSON.stringify(["Anna", "Ben", "Post"]) }, "x");
    expect(res.status).toBe(201);
    expect(docOf(res.data.item.id).id).toBe(doc.data.id);
    expect(res.data.item).toMatchObject({
      tags: ["Post"],
      people: [
        { id: viewerId, name: "Ben" },
        { id: editorId, name: "Anna" },
      ],
    });
  });

  it("checks the list", async () => {
    const tooMany = Array.from({ length: 51 }, (_, i) => `t${i}`);
    expect((await put("a.pdf", { finderTags: JSON.stringify(tooMany) })).status).toBe(400);
    // 50 tags and members' names besides: fine.
    const res = await put("b.pdf", { finderTags: JSON.stringify([...tooMany.slice(0, 50), "Ben"]) });
    expect(res.status).toBe(201);
    expect(res.data.item.people).toEqual([{ id: viewerId, name: "Ben" }]);
    for (const bad of ["x", "[1]", '"a"']) expect((await put("c.pdf", { finderTags: bad })).status).toBe(400);
    expect((await view("PUT", `${F}/upload?${new URLSearchParams({ name: "d.pdf", finderTags: '["Ben"]' })}`, "d")).status).toBe(403);
  });
});
