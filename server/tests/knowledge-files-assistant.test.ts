// The assistant and the family's files on the server (lib/assistant/tools/knowledge-files.ts):
// listing, filing (names, tags, the trash; no folders), the family's tags as a whole and notes, each with undo steps that the family
// API takes, all or nothing; who gets the tools; and looking at pages without a linked folder.

import { eq } from "drizzle-orm";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { cleanContext } from "@/lib/assistant/chat";
import type { NetOptions } from "@/lib/assistant/net";
import { runTool, type ToolContext, TOOLS, toolsFor, type UndoStep } from "@/lib/assistant/tools";
import { DrizzleCalendarStore } from "@/lib/calendar/store";
import { kbDocumentPeople, kbDocuments, kbNodes, kbTags } from "@/lib/db/schema";
import { addPerson, familyNames } from "@/lib/families/people";
import { DrizzleFinanceStore } from "@/lib/finance/store";
import { ensureFolder } from "@/lib/knowledge/folders";
import { KnowledgeRunner } from "@/lib/knowledge/runner";
import { searchKnowledge } from "@/lib/knowledge/search";
import { allowDocuments, type AssistantTest, assistantTest, configureDocuments, net } from "@/lib/test/assistant";
import { NOW } from "@/lib/test/factories";
import { filesCaller, filesOnDisk, mediaFolder, sha } from "@/lib/test/files";
import { overrideSettings } from "@/lib/settings/current";
import { resetSettings } from "@/lib/settings/store";

const F = "/knowledge/files";
const CONTEXT = { today: "2026-11-02", year: 2026, lang: "en", page: "overview" };

let t: AssistantTest;
let media: ReturnType<typeof mediaFolder>;
let edit: ReturnType<typeof filesCaller>;

beforeEach(() => {
  media = mediaFolder();
  t = assistantTest();
  allowDocuments(t.db, t.familyId, t.editor.id);
  edit = filesCaller(t.db, t.familyId, t.editor.id);
});

afterEach(async () => {
  await t.stop();
  media.clean();
  resetSettings();
});

// eslint-disable-next-line @typescript-eslint/no-explicit-any
type Res = { ok: boolean; result: any; summary: string; change?: { kind: string; summary: string; undo: UndoStep[] }; pages?: any };

const ctx = (extra: Partial<ToolContext> = {}): ToolContext => ({
  lang: "en",
  calendar: new DrizzleCalendarStore(t.db),
  finance: new DrizzleFinanceStore(t.db),
  db: t.db,
  familyId: t.familyId,
  net: {} as NetOptions,
  search: null,
  userId: t.editor.id,
  today: CONTEXT.today,
  now: () => NOW,
  knowledge: true,
  filesOnServer: true,
  ...extra,
});
const run = async (name: string, args: unknown, c = ctx()): Promise<Res> => (await runTool(name, JSON.stringify(args), c, new Set(Object.keys(TOOLS)))) as Res;
const change = (ops: unknown[], extra: object = {}) => run("change_knowledge_files", { ops, ...extra });
const write = (ops: unknown[], c = ctx()) => run("write_knowledge_notes", { ops }, c);

async function upload(name: string, content = name, params: Record<string, string> = {}) {
  const res = await edit("PUT", `${F}/upload?${new URLSearchParams({ name, ...params })}`, content);
  expect(res.status).toBe(201);
  return res.data.item;
}

/** The app's Undo: the steps on the family API, in order. */
async function undo(res: Res) {
  for (const step of res.change!.undo) {
    expect(step.path).toMatch(/^\/[\w\-/?=&.%]*$/);
    expect([step, (await edit(step.method, step.path, step.body)).status]).toEqual([step, 200]);
  }
}

/** Every node as it stands, without what any change moves. */
const tree = () =>
  t.db
    .select()
    .from(kbNodes)
    .orderBy(kbNodes.id)
    .all()
    .map(({ id, parentId, name, tags, hash, trashedWith, reviewedAt }) => ({ id, parentId, name, tags, hash, trashedWith, fresh: reviewedAt === null }));
const doc = (nodeId: string) => t.db.select().from(kbDocuments).where(eq(kbDocuments.nodeId, nodeId)).get()!;

describe("list_knowledge_files", () => {
  it("lists the files, by name, by tag, the new ones and the trash", async () => {
    const a = await upload("Police.pdf", "a", { folder: "Versicherungen", tags: '["Auto"]', mtime: "1700000000000" });
    const b = await upload("Brief.pdf", "b", { source: "inbox", tags: '["Ärzte"]' });
    const c = await upload("Alt.pdf", "c", { tags: '["Auto"]' });
    await edit("POST", `${F}/items/${c.id}/trash`);
    const names = (r: Res) => r.result.files.map((f: { name: string }) => f.name);

    const top = await run("list_knowledge_files", {});
    expect(names(top)).toEqual(["Brief.pdf", "Police.pdf"]);
    expect(top.change).toBeUndefined();
    expect(top.result.files[1]).toEqual({ id: a.id, name: "Police.pdf", bytes: 1, modified: "2023-11-14", documentId: a.documentId, tags: ["Auto", "Versicherungen"] });
    for (const tag of ["auto", "VERSICHERUNGEN", " Auto "]) expect([tag, names(await run("list_knowledge_files", { tag }))]).toEqual([tag, ["Police.pdf"]]);
    expect(names(await run("list_knowledge_files", { tag: "Ärzte" }))).toEqual(["Brief.pdf"]);
    expect(names(await run("list_knowledge_files", { tag: "Auto", name: "brief" }))).toEqual([]);
    expect(names(await run("list_knowledge_files", { name: "POLI" }))).toEqual(["Police.pdf"]);
    expect((await run("list_knowledge_files", { new: true })).result.files).toMatchObject([{ id: b.id, new: true }]);
    expect((await run("list_knowledge_files", { trash: true })).result.files).toMatchObject([{ id: c.id, trashedAt: "2026-11-01" }]);
    // No folders to list.
    expect(TOOLS.list_knowledge_files.spec.parameters.properties).not.toHaveProperty("folder");
    const page = await run("list_knowledge_files", { limit: 1 });
    expect(names(await run("list_knowledge_files", { limit: 1, cursor: page.result.nextCursor }))).toEqual(["Police.pdf"]);
    // search_knowledge knows the new ones too.
    await edit("PUT", `${F}/items/${b.id}/text`, { hash: b.hash, reader: 2, pages: ["deductible"] });
    await edit("PUT", `${F}/items/${a.id}/text`, { hash: a.hash, reader: 2, pages: ["deductible"] });
    await index();
    expect((await run("search_knowledge", { query: "deductible" })).result.hits).toHaveLength(2);
    expect((await run("search_knowledge", { query: "deductible", new: true })).result.hits).toMatchObject([{ name: "Brief.pdf" }]);
  });

  it("a long list stops where the result is full, and goes on from there", async () => {
    for (let i = 0; i < 80; i++) await upload(`${String(i).padStart(2, "0")} ${"x".repeat(150)}.txt`, String(i));
    const seen: string[] = [];
    let cursor: string | undefined;
    do {
      const res = await run("list_knowledge_files", { cursor });
      expect(JSON.stringify(res.result).length).toBeLessThanOrEqual(16_000);
      seen.push(...res.result.files.map((f: { name: string }) => f.name.slice(0, 2)));
      cursor = res.result.nextCursor;
    } while (cursor);
    expect(seen).toEqual(Array.from({ length: 80 }, (_, i) => String(i).padStart(2, "0")));
  });

  it("doesn't know what an editor left out, whoever asks", async () => {
    const a = await upload("secret.txt", "a");
    await edit("POST", `/knowledge/documents/${a.documentId}/exclude`, { excluded: true });
    expect((await run("list_knowledge_files", {})).result.files).toEqual([]);
    expect((await run("list_knowledge_files", { name: "secret" })).result.files).toEqual([]);
    for (const item of [a.id, a.documentId, "secret.txt"]) {
      expect((await change([{ op: "trash", item }])).result.error).toMatch(/^ops\[0\]: No file "/);
    }
    expect((await write([{ op: "update", path: "secret.txt", append: "x" }])).result.error).toMatch(/No note/);
  });
});

describe("change_knowledge_files", () => {
  it("files documents in one go, and everything can be undone", async () => {
    const a = await upload("scan1.pdf", "a", { source: "inbox" });
    const b = await upload("b.pdf", "b", { tags: '["Alt"]' });
    const c = await upload("c.pdf", "c", { folder: "Sonstiges" });
    const before = tree();
    const res = await change([
      { op: "rename", item: a.documentId, name: "Police Allianz.pdf" },
      { op: "tag", item: "Police Allianz.pdf", tags: ["Versicherungen", "Auto"] },
      { op: "tag", item: b.id, tags: ["Auto", "Versicherung"] },
      { op: "trash", item: "c.pdf" },
      { op: "reviewed", item: b.id },
    ]);
    expect(res).toMatchObject({ ok: true, summary: "5 changes to the family's files", change: { kind: "knowledge", summary: "5 changes to the family's files" } });
    expect(res.result.files[1]).toMatchObject({ id: a.id, name: "Police Allianz.pdf", tags: ["Versicherungen", "Auto"] });
    expect(doc(a.id)).toMatchObject({ path: "Police Allianz.pdf", tags: '["Versicherungen","Auto"]' });
    expect(doc(c.id).trashed).toBe(true);
    await undo(res);
    // As before (also *New*).
    expect(tree()).toEqual(before);
    expect((await edit("GET", `${F}/items/root/children`)).data.items.map((i: { name: string }) => i.name)).toEqual(["b.pdf", "c.pdf", "scan1.pdf"]);
    expect((await edit("GET", `${F}/items/${a.id}`)).data.item).toEqual({ ...a, version: expect.any(String) });
    // Folders aren't made, nor anything moved into one.
    for (const op of [{ op: "create_folder", path: "Auto" }, { op: "move", item: "b.pdf", folder: "Auto" }]) {
      expect((await change([op])).result.error).toBe("ops[0]: op must be rename, tag, people, trash, restore, reviewed, restore_version, add_tag, rename_tag, remove_tag or color_tag");
    }
    expect(JSON.stringify(TOOLS.change_knowledge_files.spec)).not.toMatch(/folder/i);
  });

  it("changes nothing when one op can't be done", async () => {
    await upload("a.pdf", "a");
    await upload("b.pdf", "b");
    const before = tree();
    const res = await change([{ op: "rename", item: "a.pdf", name: "c.pdf" }, { op: "rename", item: "b.pdf", name: "C.PDF" }]);
    expect(res).toMatchObject({ ok: false, result: { error: "ops[1]: “c.pdf” already exists here" } });
    expect(tree()).toEqual(before);
    expect((await change([])).ok).toBe(false);
    expect((await change([{ op: "burn", item: "a.pdf" }])).result.error).toMatch(/op must be/);
    expect((await change([{ op: "rename", item: "a.pdf", name: "../x" }])).ok).toBe(false);
    expect((await change([{ op: "trash", item: "" }])).ok).toBe(false);
    // Nothing changed: nothing to undo.
    expect((await change([{ op: "rename", item: "a.pdf", name: "a.pdf" }])).change).toBeUndefined();
  });

  it("restores from the trash, names one change, asks before many files go", async () => {
    const a = await upload("a.pdf", "a");
    const gone = await change([{ op: "trash", item: "a.pdf" }]);
    expect(gone.summary).toBe("Moved “a.pdf” to the trash");
    const back = await run("change_knowledge_files", { ops: [{ op: "restore", item: a.id }] }, ctx({ lang: "de" }));
    expect(back.summary).toBe("„a.pdf“ wiederhergestellt");
    await undo(back);
    expect(doc(a.id).trashed).toBe(true);
    const many = [];
    for (let i = 0; i < 11; i++) many.push({ op: "trash", item: (await upload(`${i}.txt`, String(i))).id });
    expect((await change(many.slice(0, 10))).ok).toBe(true);
    for (const op of many.slice(0, 10)) await edit("POST", `${F}/items/${op.item}/restore`);
    expect((await change(many)).result).toMatchObject({ needsConfirmation: true });
    expect((await change(many, { confirmed: true })).ok).toBe(true);
  });

  it("undoes a restore: back in the trash under the name it had there", async () => {
    const a = await upload("a.pdf", "a");
    const b = await upload("b.pdf", "b");
    for (const item of [a, b]) await edit("POST", `${F}/items/${item.id}/trash`);
    await upload("a.pdf", "another");
    const before = tree();
    for (const item of [a, b]) {
      const back = await change([{ op: "restore", item: item.id }]);
      expect(back.result.files[0].name).toBe(item === a ? "a 2.pdf" : "b.pdf");
      expect(back.change!.undo[0]).toEqual({ method: "POST", path: `${F}/items/${item.id}/trash`, ...(item === a ? { body: { parentId: "root", name: "a.pdf" } } : {}) });
      await undo(back);
      expect(tree()).toEqual(before);
      expect(doc(item.id)).toMatchObject({ path: item.name, trashed: true });
    }
  });

  it("is an editor's, checked again as it runs", async () => {
    await upload("a.pdf", "a");
    const viewer = ctx({ userId: t.viewer.id });
    expect((await run("list_knowledge_files", {}, viewer)).ok).toBe(true);
    expect((await run("change_knowledge_files", { ops: [{ op: "trash", item: "a.pdf" }] }, viewer)).result.error).toMatch(/only view/);
    expect((await write([{ op: "create", path: "x", content: "x" }], viewer)).result.error).toMatch(/only view/);
    expect((await run("list_knowledge_files", {}, ctx({ filesOnServer: false }))).ok).toBe(false);
  });
});

describe("change_knowledge_files: whose a file is", () => {
  const nameOf = (id: string) => familyNames(t.db, t.familyId).find((m) => m.id === id)!.name;
  const peopleOf = (nodeId: string) =>
    t.db
      .select()
      .from(kbDocumentPeople)
      .where(eq(kbDocumentPeople.documentId, doc(nodeId).id))
      .orderBy(kbDocumentPeople.position)
      .all()
      .map((p) => p.userId ?? p.personId);

  it("sets the people of files a tag named, takes the tag off, all in one call; undone exactly", async () => {
    const { person: leo } = addPerson(t.db, { id: t.editor.id }, t.familyId, { name: "Leo" }, NOW);
    const me = nameOf(t.editor.id);
    const a = await upload("a.pdf", "a", { tags: `["${me}","Steuer"]` });
    const b = await upload("b.pdf", "b", { tags: `["${me}"]` });
    const before = tree();
    const res = await change([
      { op: "people", item: a.id, people: [me.toUpperCase()] },
      { op: "people", item: "b.pdf", people: [me, "leo", leo.id] },
      { op: "remove_tag", tag: me },
    ]);
    expect(res).toMatchObject({ ok: true, summary: "3 changes to the family's files" });
    expect(peopleOf(a.id)).toEqual([t.editor.id]);
    expect(peopleOf(b.id)).toEqual([t.editor.id, leo.id]);
    expect(doc(a.id)).toMatchObject({ peopleEdited: true, tags: '["Steuer"]' });
    expect(res.result.files[0]).toMatchObject({ id: a.id, people: [me], tags: ["Steuer"] });
    // The list says whose a file is.
    const listed = (await run("list_knowledge_files", {})).result.files;
    expect(listed.map((f: { people?: string[] }) => f.people)).toEqual([[me], [me, "Leo"]]);
    await undo(res);
    expect(tree()).toEqual(before);
    expect([peopleOf(a.id), peopleOf(b.id)]).toEqual([[], []]);
    expect([doc(a.id).peopleEdited, doc(b.id).peopleEdited]).toEqual([false, false]);
  });

  it("undoing gives the card its say back; the same people again change nothing", async () => {
    const a = await upload("a.pdf");
    t.db.update(kbDocuments).set({ personUserId: t.viewer.id }).where(eq(kbDocuments.nodeId, a.id)).run();
    expect(peopleOf(a.id)).toEqual([t.viewer.id]);
    const res = await change([{ op: "people", item: a.documentId, people: [] }]);
    expect(res).toMatchObject({ ok: true, summary: "Changed whose “a.pdf” is" });
    expect(peopleOf(a.id)).toEqual([]);
    await undo(res);
    expect(peopleOf(a.id)).toEqual([t.viewer.id]);
    expect(doc(a.id).peopleEdited).toBe(false);
    // A new card's person changes them again.
    t.db.update(kbDocuments).set({ personUserId: t.editor.id }).where(eq(kbDocuments.nodeId, a.id)).run();
    expect(peopleOf(a.id)).toEqual([t.editor.id]);
    await change([{ op: "people", item: a.id, people: [nameOf(t.editor.id)] }]);
    expect((await change([{ op: "people", item: a.id, people: [nameOf(t.editor.id)] }])).change).toBeUndefined();
  });

  it("refuses strangers, files in the trash, and changes nothing then", async () => {
    const a = await upload("a.pdf");
    const b = await upload("b.pdf");
    await change([{ op: "trash", item: b.id }]);
    const bad = await change([{ op: "people", item: a.id, people: [nameOf(t.editor.id)] }, { op: "people", item: a.id, people: ["Nobody"] }]);
    expect(bad.result.error).toMatch(/^ops\[1\]: "Nobody" isn't a member of the family/);
    expect((await change([{ op: "people", item: a.id, people: "x" }])).result.error).toMatch(/people must be a list/);
    expect((await change([{ op: "people", item: b.id, people: [] }])).result.error).toMatch(/in the trash/);
    expect([peopleOf(a.id), doc(a.id).peopleEdited]).toEqual([[], false]);
  });
});

describe("change_knowledge_files: the family's tags", () => {
  const tags = async () => (await edit("GET", "/knowledge/tags")).data.tags;
  const entries = () => t.db.select({ name: kbTags.name }).from(kbTags).orderBy(kbTags.name).all().map((e) => e.name);
  /** The app's Undo, where adding a tag back answers 201 (200: a file has it). */
  async function undoAll(res: Res) {
    for (const step of res.change!.undo) {
      const { status } = await edit(step.method, step.path, step.body);
      expect([step, status === 201 && step.path === "/knowledge/tags" ? 200 : status]).toEqual([step, 200]);
    }
  }

  it("lists the family's tags, those no file has yet too", async () => {
    await upload("a.pdf", "a", { tags: '["Auto"]' });
    await edit("POST", "/knowledge/tags", { tag: "Steuern" });
    const res = await run("list_knowledge_files", { tags: true });
    expect(res).toMatchObject({ ok: true, summary: "2 tags", result: { tags: [{ tag: "Auto", count: 1 }, { tag: "Steuern", count: 0 }] } });
    expect(res.result).not.toHaveProperty("files");
    expect((await run("list_knowledge_files", { tags: true }, ctx({ userId: t.viewer.id }))).ok).toBe(true);
  });

  it("adds a tag; undone by taking it off again; one there already changes nothing", async () => {
    await upload("a.pdf", "a", { tags: '["Auto"]' });
    const res = await change([{ op: "add_tag", tag: " Steuern " }]);
    expect(res).toMatchObject({ ok: true, summary: "Added the tag “Steuern”", result: { files: [], tags: [{ tag: "Auto", count: 1 }, { tag: "Steuern", count: 0 }] } });
    expect(res.change!.undo).toEqual([{ method: "POST", path: "/knowledge/tags/remove", body: { tag: "Steuern" } }]);
    expect(entries()).toEqual(["Steuern"]);
    for (const tag of ["steuern", "auto"]) {
      const again = await run("change_knowledge_files", { ops: [{ op: "add_tag", tag }] }, ctx({ lang: "de" }));
      expect(again).toMatchObject({ ok: true, summary: `Tag „${tag}“ hinzugefügt` });
      expect(again.change).toBeUndefined();
    }
    await undo(res);
    expect(entries()).toEqual([]);
    expect(await tags()).toEqual([{ tag: "Auto", count: 1 }]);
    for (const tag of [undefined, "", "  ", "x".repeat(101)]) expect((await change([{ op: "add_tag", tag }])).result.error).toMatch(/^ops\[0\]: tag/);
  });

  it("renames a tag on every file, the trash too, merging into one there; undone exactly", async () => {
    const a = await upload("a.pdf", "a", { tags: '["Steuer","2025"]' });
    const b = await upload("b.pdf", "b", { tags: '["2025","Steuern","Steuer"]' });
    const c = await upload("c.pdf", "c", { tags: '["Steuer"]' });
    await edit("POST", `${F}/items/${c.id}/trash`);
    await upload("d.pdf", "d", { tags: '["steuer"]' });
    t.db.insert(kbTags).values({ id: "t1", familyId: t.familyId, name: "steuer", nameKey: "steuer", createdAt: NOW }).run();
    await edit("POST", "/knowledge/tags", { tag: "Bank" });
    const before = tree();
    const beforeTags = await tags();

    const res = await change([{ op: "rename_tag", tag: "Steuer", name: "Steuern" }]);
    expect(res).toMatchObject({ ok: true, summary: "Renamed the tag “Steuer” to “Steuern”" });
    expect(res.result.tags).toEqual([
      { tag: "2025", count: 2 },
      { tag: "Steuern", count: 2 },
      { tag: "steuer", count: 1 },
      { tag: "Bank", count: 0 },
    ]);
    expect(res.result.files.map((f: { id: string }) => f.id).sort()).toEqual([a.id, b.id, c.id].sort());
    expect(doc(a.id).tags).toBe('["Steuern","2025"]');
    expect(doc(b.id).tags).toBe('["2025","Steuern"]');
    expect(doc(c.id).tags).toBe('["Steuern"]');
    // The list's entry ("steuer", case ignored) was renamed with it.
    expect(entries()).toEqual(["Bank", "Steuern"]);
    const old = { a: '["Steuer","2025"]', b: '["2025","Steuern","Steuer"]', c: '["Steuer"]' };
    const patches = [a, b, c]
      .sort((x, y) => (x.id < y.id ? -1 : 1))
      .map((f) => ({ method: "PATCH", path: `${F}/items/${f.id}`, body: { tags: JSON.parse(old[f.name[0] as "a" | "b" | "c"]) } }));
    expect(res.change!.undo).toEqual([{ method: "POST", path: "/knowledge/tags", body: { tag: "steuer" } }, ...patches.reverse()]);
    await undoAll(res);
    expect(tree()).toEqual(before);
    expect(await tags()).toEqual(beforeTags);
    // d.pdf has "steuer", so the list needs no entry for it; "Steuern" keeps the renamed one.
    expect(entries()).toEqual(["Bank", "Steuern"]);
  });

  it("merges a tag into one on the list already: its entry goes, and comes back with the undo", async () => {
    const a = await upload("a.pdf", "a", { tags: '["Alt"]' });
    await edit("POST", "/knowledge/tags", { tag: "Alt" }); // used: not added
    t.db.insert(kbTags).values({ id: "t1", familyId: t.familyId, name: "Alt", nameKey: "alt", createdAt: NOW }).run();
    await edit("POST", "/knowledge/tags", { tag: "Neu" });
    const res = await change([{ op: "rename_tag", tag: "Alt", name: "neu" }]);
    expect(entries()).toEqual(["Neu"]);
    expect(doc(a.id).tags).toBe('["neu"]');
    expect(res.change!.undo).toEqual([
      { method: "POST", path: "/knowledge/tags", body: { tag: "Alt" } },
      { method: "PATCH", path: `${F}/items/${a.id}`, body: { tags: ["Alt"] } },
    ]);
    await undoAll(res);
    expect(entries()).toEqual(["Alt", "Neu"]);
    expect(doc(a.id).tags).toBe('["Alt"]');
  });

  it("colors a tag; undone by its color before; a removed colored tag gets its color back too", async () => {
    const a = await upload("a.pdf", "a", { tags: '["Bank"]' });
    const res = await change([{ op: "color_tag", tag: "Bank", color: "blue" }]);
    expect(res).toMatchObject({ ok: true, summary: "Colored the tag “Bank” blue", result: { tags: [{ tag: "Bank", count: 1, color: "blue" }] } });
    expect(res.change!.undo).toEqual([{ method: "POST", path: "/knowledge/tags/color", body: { tag: "Bank", color: null } }]);
    expect((await run("change_knowledge_files", { ops: [{ op: "color_tag", tag: "Bank", color: null }] }, ctx({ lang: "de" }))).summary).toBe("Farbe von Tag „Bank“ entfernt");
    await change([{ op: "color_tag", tag: "Bank", color: "red" }]);
    const removed = await change([{ op: "remove_tag", tag: "Bank" }]);
    expect(removed.change!.undo).toEqual([
      { method: "POST", path: "/knowledge/tags", body: { tag: "Bank" } },
      { method: "PATCH", path: `${F}/items/${a.id}`, body: { tags: ["Bank"] } },
      { method: "POST", path: "/knowledge/tags/color", body: { tag: "Bank", color: "red" } },
    ]);
    await undoAll(removed);
    expect(await tags()).toEqual([{ tag: "Bank", count: 1, color: "red" }]);
    expect((await change([{ op: "color_tag", tag: "Bank", color: "pink" }])).result.error).toMatch(/^ops\[0\]: color must be one of/);
    expect((await change([{ op: "color_tag", tag: "Nirgends", color: "red" }])).result.error).toMatch(/^ops\[0\]: The family has no such tag/);
  });

  it("removes a tag from every file and the list; one nobody has is an error", async () => {
    const a = await upload("a.pdf", "a", { tags: '["Alt","Neu"]' });
    await upload("b.pdf", "b", { tags: '["Neu"]' });
    await edit("POST", "/knowledge/tags", { tag: "Leer" });
    const res = await run("change_knowledge_files", { ops: [{ op: "remove_tag", tag: "Alt" }, { op: "remove_tag", tag: "Leer" }] }, ctx({ lang: "de" }));
    expect(res).toMatchObject({ ok: true, summary: "2 Änderungen an den Dateien der Familie", result: { tags: [{ tag: "Neu", count: 2 }] } });
    expect(res.result.files).toMatchObject([{ id: a.id, tags: ["Neu"] }]);
    expect(res.change!.undo).toEqual([
      { method: "POST", path: "/knowledge/tags", body: { tag: "Leer" } },
      { method: "PATCH", path: `${F}/items/${a.id}`, body: { tags: ["Alt", "Neu"] } },
    ]);
    expect((await run("change_knowledge_files", { ops: [{ op: "remove_tag", tag: "Neu" }] }, ctx({ lang: "de" }))).summary).toBe("Tag „Neu“ entfernt");
    expect((await change([{ op: "remove_tag", tag: "Nirgends" }])).result.error).toMatch(/^ops\[0\]: No file has the tag "Nirgends"/);
    expect((await change([{ op: "remove_tag", tag: "" }])).result.error).toBe("ops[0]: tag must be a tag");
    expect((await change([{ op: "rename_tag", tag: "Neu" }])).result.error).toBe("ops[0]: name must be a tag");
  });

  it("all ops of a call or none", async () => {
    const a = await upload("a.pdf", "a", { tags: '["Alt"]' });
    const before = tree();
    const res = await change([
      { op: "add_tag", tag: "Neu" },
      { op: "rename_tag", tag: "Alt", name: "Neu" },
      { op: "rename", item: a.id, name: "b.pdf" },
      { op: "rename_tag", tag: "Neu", name: "  " },
    ]);
    expect(res).toMatchObject({ ok: false, result: { error: "ops[3]: name must be a tag" } });
    expect(tree()).toEqual(before);
    expect(entries()).toEqual([]);
    expect(await tags()).toEqual([{ tag: "Alt", count: 1 }]);
  });

  it("asks before more than 10 files change", async () => {
    for (let i = 0; i < 11; i++) await upload(`${i}.txt`, String(i), { tags: i < 6 ? '["A"]' : '["B"]' });
    expect((await change([{ op: "rename_tag", tag: "A", name: "X" }])).ok).toBe(true);
    const before = tree();
    const many = [{ op: "rename_tag", tag: "X", name: "Y" }, { op: "remove_tag", tag: "B" }];
    expect((await change(many)).result).toMatchObject({ needsConfirmation: true });
    expect(tree()).toEqual(before);
    const done = await change(many, { confirmed: true });
    expect(done.ok).toBe(true);
    expect(done.change!.undo).toHaveLength(11);
    expect(await tags()).toEqual([{ tag: "Y", count: 6 }]);
  });

  it("is an editor's, never an agent's", async () => {
    await upload("a.pdf", "a", { tags: '["Alt"]' });
    for (const op of [{ op: "add_tag", tag: "Neu" }, { op: "rename_tag", tag: "Alt", name: "Neu" }, { op: "remove_tag", tag: "Alt" }]) {
      expect((await run("change_knowledge_files", { ops: [op] }, ctx({ userId: t.viewer.id }))).result.error).toMatch(/only view/);
      expect((await run("change_knowledge_files", { ops: [op] }, ctx({ agent: true }))).ok).toBe(false);
    }
    expect(entries()).toEqual([]);
    expect(await tags()).toEqual([{ tag: "Alt", count: 1 }]);
  });
});

async function index() {
  const runner = new KnowledgeRunner(t.db, { now: () => NOW, log: () => {} });
  runner.tick();
  while (runner.active) await new Promise((r) => setTimeout(r, 5));
  await runner.stop(100);
}

describe("write_knowledge_notes", () => {
  const read = async (id: string) => (await edit("GET", `${F}/items/${id}/content`)).bytes.toString();

  it("writes notes at once, findable without a device, and undoes them", async () => {
    await edit("GET", `${F}/items/root`); // the app has opened the files
    const res = await write([
      { op: "create", path: "Notes/Car", content: "# Car\n\nOil: 5W-30\n", tags: ["Auto"] },
      { op: "create", path: "Notes/House.md", content: "Boiler serviced\n" },
    ]);
    expect(res).toMatchObject({ ok: true, summary: "Wrote 2 notes" });
    // A path's folders are tags: there are no folders.
    const [car, house] = res.result.notes;
    expect([car.path, house.path]).toEqual(["Car.md", "House.md"]);
    expect(await read(car.id)).toBe("# Car\n\nOil: 5W-30\n");
    expect(doc(car.id)).toMatchObject({ id: car.documentId, path: "Car.md", status: "pending", reader: 1, tags: '["Auto","Notes"]' });
    expect(doc(house.id).tags).toBe('["Notes"]');
    expect(t.db.select().from(kbNodes).where(eq(kbNodes.kind, "folder")).all()).toHaveLength(1);
    await index();
    expect(searchKnowledge(t.db, t.familyId, "boiler")).toHaveLength(1);

    const changed = await write([
      { op: "update", documentId: car.documentId, append: "Tyres: winter" },
      { op: "update", path: "car.md", replace: [{ find: "5W-30", with: "0W-20" }], tags: ["Kfz"] },
    ]);
    expect(changed.summary).toBe("Wrote the note “Car.md”");
    expect(await read(car.id)).toBe("# Car\n\nOil: 0W-20\n\nTyres: winter\n");
    await undo(changed);
    expect(await read(car.id)).toBe("# Car\n\nOil: 5W-30\n");
    expect(doc(car.id).tags).toBe('["Auto","Notes"]');
    await undo(res);
    expect((await edit("GET", `${F}/items/root/children`)).data.items).toEqual([]);
    expect(filesOnDisk(media.dir, t.familyId).temps).toBe(0);
  });

  it("works on the file itself, read or not, and refuses what isn't a note", async () => {
    const a = await upload("todo.txt", "milk\n");
    expect(doc(a.id).reader).toBe(0);
    expect((await write([{ op: "update", path: "todo.txt", append: "bread" }])).ok).toBe(true);
    expect(await read(a.id)).toBe("milk\n\nbread\n");
    await edit("PUT", `${F}/upload?name=latin.txt`, Buffer.from([0x4b, 0xfc, 0x6e]));
    await upload("big.md", "x".repeat(300_000));
    await upload("a.pdf", "pdf");
    for (const path of ["latin.txt", "big.md", "a.pdf", "none.md"]) {
      expect([path, (await write([{ op: "update", path, append: "x" }])).ok]).toEqual([path, false]);
    }
    expect((await write([{ op: "create", path: "TODO.txt", content: "x" }])).ok).toBe(true); // "TODO.txt.md"
    expect((await write([{ op: "create", path: "todo.txt.MD", content: "x" }])).result.error).toMatch(/already exists/);
    // A name is a name, whatever "folder" it says it's in.
    expect((await write([{ op: "create", path: "Lists/todo.txt.md", content: "x" }])).result.error).toMatch(/already exists/);
    // One that fails takes the others along.
    const before = tree();
    expect((await write([{ op: "create", path: "y", content: "y" }, { op: "create", path: "a/.x", content: "x" }])).ok).toBe(false);
    expect((await write([{ op: "create", path: "y", content: "y" }, { op: "create", path: "Other/y.md", content: "x" }])).ok).toBe(false);
    expect(tree()).toEqual(before);
    expect(filesOnDisk(media.dir, t.familyId).temps).toBe(0);
  });

  it("only tags: the text stays", async () => {
    const a = await upload("n.md", "note");
    const res = await write([{ op: "update", path: "n.md", tags: ["A"] }]);
    expect(res.change!.undo).toEqual([{ method: "PATCH", path: `${F}/items/${a.id}`, body: { tags: [] } }]);
    expect((await edit("GET", `${F}/items/${a.id}/versions`)).data.versions).toEqual([]);
  });
});

describe("files: which tools a chat gets", () => {
  const FILE_TOOLS = ["list_knowledge_files", "change_knowledge_files", "write_knowledge_notes"];

  it("toolsFor: reading for everyone, changes with writes, none with the module off", () => {
    const names = (opts: Partial<Parameters<typeof toolsFor>[0]>) =>
      toolsFor({ writes: true, search: false, knowledge: true, ...opts }).map((x) => x.function.name).filter((n) => [...FILE_TOOLS, "edit_knowledge_notes", "view_knowledge_pages"].includes(n));
    expect(names({})).toEqual([]);
    expect(names({ filesOnServer: true })).toEqual(FILE_TOOLS);
    expect(names({ filesOnServer: true, writes: false })).toEqual(["list_knowledge_files"]);
    expect(names({ filesOnServer: true, knowledge: false })).toEqual([]);
    expect(names({ knowledgePages: true })).toEqual(["view_knowledge_pages"]);
    overrideSettings({ modules: { disabled: ["knowledge"] } });
    expect(names({ filesOnServer: true, knowledgePages: true })).toEqual([]);
  });

  it("a chat: by where the family's files are, what the app can do and who asks", async () => {
    await configureDocuments(t);
    expect(cleanContext({ ...CONTEXT, knowledgeFiles: true }).knowledgeFiles).toBe(true);
    expect(cleanContext({ ...CONTEXT, knowledgeFiles: "yes" })).not.toHaveProperty("knowledgeFiles");
    const ask = async (context: object, call = t.call) => {
      const chat = await call("POST", `${t.ai}/chats`, { text: "hello", ...CONTEXT, ...context });
      expect(chat.status, JSON.stringify(chat.data)).toBe(200);
      const id = chat.data[0].data.id;
      while ((await call("GET", `${t.ai}/chats/${id}`)).data.chat.status !== "idle") await new Promise((r) => setTimeout(r, 10));
      const tools: string[] = (net.aiBody?.tools ?? []).map((x: { function: { name: string } }) => x.function.name);
      return { tools: tools.filter((n) => /knowledge/.test(n)).sort(), system: String(net.aiBody.messages[0].content) };
    };
    const READ = ["knowledge_values", "read_knowledge", "search_knowledge"];
    const sorted = (...n: string[]) => [...READ, ...n].sort();
    // An app that knows the server's files, a family that has none: its first note goes there.
    expect((await ask({})).tools).toEqual([]);
    expect((await ask({ knowledgeFiles: true })).tools).toEqual(sorted(...FILE_TOOLS, "view_knowledge_pages"));
    const folder = ensureFolder(t.db, t.familyId, null, NOW).folder.id;
    // A linked folder, nothing on the server yet: the app writes the notes, as before.
    expect((await ask({ knowledgeFolder: folder })).tools).toEqual(sorted("edit_knowledge_notes", "view_knowledge_pages"));
    expect((await ask({ knowledgeFolder: folder, knowledgeFiles: true })).tools).toEqual(sorted("edit_knowledge_notes", "view_knowledge_pages"));
    // Files on the server: there, whatever the app has linked.
    await upload("a.pdf", "a");
    const there = await ask({ knowledgeFolder: folder, knowledgeFiles: true });
    expect(there.tools).toEqual(sorted(...FILE_TOOLS, "view_knowledge_pages"));
    expect(there.system).toContain("write_knowledge_notes");
    expect(there.system).not.toContain("Notes can't be written");
    expect((await ask({})).tools).toEqual(sorted(...FILE_TOOLS));
    const viewer = await ask({ knowledgeFiles: true }, t.view);
    expect(viewer.tools).toEqual(sorted("list_knowledge_files", "view_knowledge_pages"));
    expect(viewer.system).toContain("list_knowledge_files");
    expect(viewer.system).not.toContain("write_knowledge_notes");
  });

  it("the chat's request for pages says where the file is", async () => {
    await configureDocuments(t);
    const a = await upload("Befund.pdf", "pdf");
    const chat = await t.call("POST", `${t.ai}/chats`, { text: `look at ${a.documentId}`, ...CONTEXT, knowledgeFiles: true });
    const id = chat.data[0].data.id;
    for (;;) {
      const { data } = await t.call("GET", `${t.ai}/chats/${id}`);
      const pages = data.items.find((i: { kind: string }) => i.kind === "pages");
      if (data.chat.status === "idle" && pages) {
        expect(pages).toMatchObject({ documentId: a.documentId, nodeId: a.id });
        break;
      }
      await new Promise((r) => setTimeout(r, 10));
    }
  });

  it("looks at pages of a file on the server without a linked folder", async () => {
    const a = await upload("Befund.pdf", "pdf");
    await edit("PUT", `${F}/items/${a.id}/text`, { hash: a.hash, reader: 2, pages: ["1", "2"] });
    const view = (args: object, c: Partial<ToolContext>) => run("view_knowledge_pages", args, ctx(c));
    expect((await view({ documentId: a.documentId }, { knowledgeFiles: true })).pages).toMatchObject({ documentId: a.documentId, nodeId: a.id, hash: sha("pdf"), pages: [1, 2], auto: true });
    expect((await view({ documentId: a.documentId }, {})).result.error).toMatch(/aren't on this device/);
    // One only in a folder that isn't linked here.
    const folderId = doc(a.id).folderId;
    const own = await edit("PUT", "/knowledge/documents", { folderId, path: "b.pdf", hash: sha("b"), size: 1, mtime: 1, tags: [], pages: ["x"] });
    expect((await view({ documentId: own.data.id }, { knowledgeFiles: true })).result.error).toMatch(/isn't on the server yet/);
    expect((await view({ documentId: own.data.id }, { knowledgeFiles: true, knowledgeFolder: folderId })).pages).not.toHaveProperty("nodeId");
    // In the trash it's gone.
    await edit("POST", `${F}/items/${a.id}/trash`);
    expect((await view({ documentId: a.documentId }, { knowledgeFiles: true })).result.error).toMatch(/^No document/);
  });
});
