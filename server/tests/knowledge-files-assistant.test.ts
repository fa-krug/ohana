// The assistant and the family's files on the server (lib/assistant/tools/knowledge-files.ts):
// listing, filing (folders, names, tags, the trash) and notes, each with undo steps that the family
// API takes, all or nothing; who gets the tools; and looking at pages without a linked folder.

import { eq } from "drizzle-orm";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { cleanContext } from "@/lib/assistant/chat";
import type { NetOptions } from "@/lib/assistant/net";
import { runTool, type ToolContext, TOOLS, toolsFor, type UndoStep } from "@/lib/assistant/tools";
import { DrizzleCalendarStore } from "@/lib/calendar/store";
import { kbDocuments, kbNodes } from "@/lib/db/schema";
import { DrizzleFinanceStore } from "@/lib/finance/store";
import { ensureFolder } from "@/lib/knowledge/folders";
import { KnowledgeRunner } from "@/lib/knowledge/runner";
import { searchKnowledge } from "@/lib/knowledge/search";
import { type AssistantTest, assistantTest, configure, net } from "@/lib/test/assistant";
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

/** Every file and folder as it stands, without what any change moves. */
const tree = () =>
  t.db
    .select()
    .from(kbNodes)
    .orderBy(kbNodes.id)
    .all()
    .map(({ id, parentId, name, tags, hash, trashedWith, reviewedAt }) => ({ id, parentId, name, tags, hash, trashedWith, fresh: reviewedAt === null }));
const doc = (nodeId: string) => t.db.select().from(kbDocuments).where(eq(kbDocuments.nodeId, nodeId)).get()!;

describe("list_knowledge_files", () => {
  it("lists a folder, names everywhere, the new ones and the trash", async () => {
    const a = await upload("Police.pdf", "a", { folder: "Versicherungen/Auto", tags: '["Auto"]', mtime: "1700000000000" });
    const b = await upload("Brief.pdf", "b", { source: "inbox" });
    const c = await upload("Alt.pdf", "c");
    await edit("POST", `${F}/items/${c.id}/trash`);
    const names = (r: Res) => r.result.files.map((f: { name: string }) => f.name);

    const top = await run("list_knowledge_files", {});
    expect(names(top)).toEqual(["Brief.pdf", "Versicherungen"]);
    expect(top.change).toBeUndefined();
    const auto = await run("list_knowledge_files", { folder: "/versicherungen/Auto/" });
    expect(auto.result.files).toEqual([
      { id: a.id, kind: "file", name: "Police.pdf", path: "Versicherungen/Auto/Police.pdf", bytes: 1, modified: "2023-11-14", documentId: a.documentId, tags: ["Auto"] },
    ]);
    expect(names(await run("list_knowledge_files", { name: "POLI" }))).toEqual(["Police.pdf"]);
    expect((await run("list_knowledge_files", { new: true })).result.files).toMatchObject([{ id: b.id, new: true }]);
    expect((await run("list_knowledge_files", { trash: true })).result.files).toMatchObject([{ id: c.id, trashedAt: "2026-11-01" }]);
    expect((await run("list_knowledge_files", { folder: "Nope" })).result.error).toMatch(/No file or folder "Nope"/);
    const page = await run("list_knowledge_files", { limit: 1 });
    expect(names(await run("list_knowledge_files", { limit: 1, cursor: page.result.nextCursor }))).toEqual(["Versicherungen"]);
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
      expect((await change([{ op: "trash", item }])).result.error).toMatch(/^ops\[0\]: No file or folder/);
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
      { op: "create_folder", path: "Versicherungen/Auto" },
      { op: "rename", item: a.documentId, name: "Police Allianz.pdf" },
      { op: "move", item: "Police Allianz.pdf", folder: "versicherungen/auto" },
      { op: "tag", item: b.id, tags: ["Auto", "Versicherung"] },
      { op: "trash", item: "Sonstiges" },
      { op: "reviewed", item: b.id },
    ]);
    expect(res).toMatchObject({ ok: true, summary: "6 changes to the family's files", change: { kind: "knowledge", summary: "6 changes to the family's files" } });
    expect(res.result.files[2]).toMatchObject({ id: a.id, path: "Versicherungen/Auto/Police Allianz.pdf" });
    expect(doc(a.id).path).toBe("Versicherungen/Auto/Police Allianz.pdf");
    expect(doc(c.id).trashed).toBe(true);
    await undo(res);
    // The folders it made are in the trash, the rest is as before (also *New*).
    expect(tree().filter((n) => before.some((x) => x.id === n.id))).toEqual(before);
    expect((await edit("GET", `${F}/items/root/children`)).data.items.map((i: { name: string }) => i.name)).toEqual(["b.pdf", "scan1.pdf", "Sonstiges"]);
    expect((await edit("GET", `${F}/items/${a.id}`)).data.item).toEqual({ ...a, version: expect.any(String) });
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
    for (let i = 0; i < 11; i++) await upload(`${i}.txt`, String(i), { folder: "Viel" });
    expect((await change([{ op: "trash", item: "Viel" }])).result).toMatchObject({ needsConfirmation: true });
    expect((await change([{ op: "trash", item: "Viel" }], { confirmed: true })).ok).toBe(true);
  });

  it("undoes a restore to the very place in the trash", async () => {
    const dir = (await edit("POST", `${F}/folders`, { parentId: "root", name: "Auto" })).data.item;
    const a = await upload("a.pdf", "a", { folder: "Auto" });
    const b = await upload("b.pdf", "b", { folder: "Auto" });
    const c = await upload("c.pdf", "c", { folder: "Auto" });
    await edit("POST", `${F}/items/${b.id}/trash`);
    await edit("POST", `${F}/items/${dir.id}/trash`);
    await upload("a.pdf", "another");
    const before = tree();
    // One that went with the folder, one that was there on its own: both come out beside it.
    for (const item of [a, b]) {
      const back = await change([{ op: "restore", item: item.id }]);
      expect(back.result.files[0].path).toBe(item === a ? "a 2.pdf" : "b.pdf");
      await undo(back);
      expect(tree()).toEqual(before);
      expect(doc(item.id)).toMatchObject({ path: `Auto/${item.name}`, trashed: true });
    }
    const folder = await change([{ op: "restore", item: dir.id }]);
    expect((await edit("GET", `${F}/items/${c.id}`)).data.item).toMatchObject({ path: "Auto/c.pdf", trashed: false });
    await undo(folder);
    expect(tree()).toEqual(before);
    // Only into a folder that is in the trash, never into itself.
    await edit("POST", `${F}/items/${dir.id}/restore`);
    const place = (id: string, body: object) => edit("POST", `${F}/items/${id}/trash`, { name: "x", withParent: true, ...body });
    expect((await place(c.id, { parentId: dir.id })).status).toBe(409);
    expect((await place(dir.id, { parentId: dir.id })).status).toBe(409);
    expect((await place(c.id, { parentId: "nope" })).status).toBe(404);
    expect((await place(c.id, { parentId: dir.id, name: "../x" })).status).toBe(400);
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
    const car = res.result.notes[0];
    expect(car.path).toBe("Notes/Car.md");
    expect(await read(car.id)).toBe("# Car\n\nOil: 5W-30\n");
    expect(doc(car.id)).toMatchObject({ id: car.documentId, status: "pending", reader: 1, tags: '["Auto"]' });
    await index();
    expect(searchKnowledge(t.db, t.familyId, "boiler")).toHaveLength(1);

    const changed = await write([
      { op: "update", documentId: car.documentId, append: "Tyres: winter" },
      { op: "update", path: "notes/car.md", replace: [{ find: "5W-30", with: "0W-20" }], tags: ["Kfz"] },
    ]);
    expect(changed.summary).toBe("Wrote the note “Car.md”");
    expect(await read(car.id)).toBe("# Car\n\nOil: 0W-20\n\nTyres: winter\n");
    await undo(changed);
    expect(await read(car.id)).toBe("# Car\n\nOil: 5W-30\n");
    expect(doc(car.id).tags).toBe('["Auto"]');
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
    // One that fails takes the others along.
    const before = tree();
    expect((await write([{ op: "create", path: "a.pdf/x", content: "x" }, { op: "create", path: "y", content: "y" }])).ok).toBe(false);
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
    await configure(t);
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
    await configure(t);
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
    expect((await view({ documentId: a.documentId }, { knowledgeFiles: true })).pages).toMatchObject({ documentId: a.documentId, nodeId: a.id, hash: sha("pdf"), pages: [1, 2], auto: false });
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
