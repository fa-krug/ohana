// Folders aren't used any more (lib/knowledge/files/flatten.ts): a database from before has its
// families' files flattened at the server's start, the folders' names become tags, the devices
// read everything anew.

import { randomUUID } from "node:crypto";
import { eq } from "drizzle-orm";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { Db } from "@/lib/db";
import { kbDocuments, kbFilesState, kbNodes } from "@/lib/db/schema";
import { takeChanges } from "@/lib/knowledge/files/changes";
import { flattenFolders } from "@/lib/knowledge/files/flatten";
import { nameKey } from "@/lib/knowledge/files/names";
import { rootOf } from "@/lib/knowledge/files/tree";
import { createTestDb } from "@/lib/test/db";
import { NOW, makeFamily, makeUser } from "@/lib/test/factories";
import { filesCaller, mediaFolder, sha } from "@/lib/test/files";

const F = "/knowledge/files";
const LATER = new Date(NOW.getTime() + 60_000);

let db: Db;
let media: ReturnType<typeof mediaFolder>;
let familyId: string;
let edit: ReturnType<typeof filesCaller>;

beforeEach(() => {
  db = createTestDb();
  media = mediaFolder();
  const editorId = makeUser(db, { name: "Anna" }).id;
  familyId = makeFamily(db, editorId).id;
  edit = filesCaller(db, familyId, editorId);
});

afterEach(() => media.clean());

const node = (id: string) => db.select().from(kbNodes).where(eq(kbNodes.id, id)).get()!;
const doc = (nodeId: string) => db.select().from(kbDocuments).where(eq(kbDocuments.nodeId, nodeId)).get()!;
const epoch = (family = familyId) => db.select().from(kbFilesState).where(eq(kbFilesState.familyId, family)).get()!.epoch;

/** A folder as the server made them before. */
function folder(name: string, parentId: string, trashedAt?: Date): string {
  const id = randomUUID();
  const trash = trashedAt ? { trashedWith: id, trashedAt } : {};
  db.insert(kbNodes)
    .values({ id, familyId, parentId, kind: "folder", name, nameKey: nameKey(name), change: takeChanges(db, familyId), createdAt: NOW, updatedAt: NOW, ...trash })
    .run();
  return id;
}

/** A file in a folder (`path`: where it was), uploaded and put there as the server did before. */
async function file(name: string, path: string, parentId: string, opts: { tags?: string[]; trashedWith?: string; trashedAt?: Date | null; inbox?: boolean } = {}) {
  const params = new URLSearchParams({ name: randomUUID(), hash: sha(path), tags: JSON.stringify(opts.tags ?? []), ...(opts.inbox ? { source: "inbox" } : {}) });
  const { item } = (await edit("PUT", `${F}/upload?${params}`, path)).data;
  const trash = opts.trashedWith ? { trashedWith: opts.trashedWith, trashedAt: opts.trashedAt ?? null } : {};
  db.update(kbNodes).set({ parentId, name, nameKey: nameKey(name), ...trash }).where(eq(kbNodes.id, item.id)).run();
  db.update(kbDocuments).set({ path, name, trashed: !!opts.trashedWith }).where(eq(kbDocuments.nodeId, item.id)).run();
  return node(item.id);
}

describe("flattening the folders", () => {
  it("puts every file at the top, its folders' names among its tags, and has the devices read anew", async () => {
    const root = rootOf(db, familyId).id;
    const top = await file("Auszug.pdf", "Auszug.pdf", root, { tags: ["Bank"] });
    const notes = await file("Notes.md", "Notes.md", root);
    const archiv = folder("Archiv", root);
    const comdirect = folder("Comdirect", archiv);
    const year = folder("2024", comdirect);
    const deep = await file("Auszug.pdf", "Archiv/Comdirect/2024/Auszug.pdf", year, { tags: ["comdirect", "Bank"], inbox: true });
    const brief = await file("Police.pdf", "Brief/Police.pdf", folder("Brief", root));
    const auto = await file("Police.pdf", "Auto/Police.pdf", folder("Auto", root));
    // In the trash: a folder with what went there with it, and a file there on its own before.
    const alt = folder("Alt", root, NOW);
    const withFolder = await file("Notes.md", "Alt/Notes.md", alt, { trashedWith: alt });
    const alone = await file("own.txt", "Alt/own.txt", alt, { trashedWith: "self", trashedAt: new Date(NOW.getTime() - 1000) });
    db.update(kbNodes).set({ trashedWith: alone.id }).where(eq(kbNodes.id, alone.id)).run();
    // Another family without folders isn't touched.
    const other = makeFamily(db, makeUser(db, { name: "Eve" }).id).id;
    rootOf(db, other);
    const otherEpoch = epoch(other);

    const before = epoch();
    const anchor = (await edit("GET", `${F}/anchor`)).data.anchor;
    const untouched = node(top.id);
    expect(flattenFolders(db, LATER)).toEqual([{ familyId, files: 5, folders: 6 }]);

    expect(node(top.id)).toEqual(untouched);
    expect(node(notes.id).name).toBe("Notes.md");
    // Top first, the tags it had first (their spelling), the names in the order of the paths.
    expect(node(deep.id)).toMatchObject({ parentId: root, name: "Auszug 2.pdf", tags: '["comdirect","Bank","Archiv","2024"]', importedAt: deep.importedAt });
    expect(doc(deep.id)).toMatchObject({ path: "Auszug 2.pdf", name: "Auszug 2.pdf", tags: '["comdirect","Bank","Archiv","2024"]' });
    expect(node(auto.id)).toMatchObject({ name: "Police.pdf", tags: '["Auto"]' });
    expect(node(brief.id)).toMatchObject({ name: "Police 2.pdf", tags: '["Brief"]' });
    expect(doc(brief.id)).toMatchObject({ path: "Police 2.pdf", tags: '["Brief"]' });
    // In the trash names may be taken twice; what a folder took there lies there on its own.
    expect(node(withFolder.id)).toMatchObject({ parentId: root, name: "Notes.md", trashedWith: withFolder.id, trashedAt: NOW, tags: '["Alt"]' });
    expect(doc(withFolder.id)).toMatchObject({ path: "Notes.md", trashed: true });
    expect(node(alone.id)).toMatchObject({ parentId: root, name: "own.txt", trashedWith: alone.id, trashedAt: new Date(NOW.getTime() - 1000) });
    expect(db.select().from(kbNodes).where(eq(kbNodes.kind, "folder")).all().map((n) => n.id).sort()).toEqual([root, rootOf(db, other).id].sort());

    // Every device reads the files anew; they hear of the moved ones as changed anyway.
    expect(epoch()).not.toBe(before);
    expect(epoch(other)).toBe(otherEpoch);
    expect((await edit("GET", `${F}/changes?since=${anchor}`)).status).toBe(410);
    expect(node(deep.id).change).toBeGreaterThan(deep.change);
    const list = await edit("GET", `${F}/items/root/children`);
    expect(list.data.items.map((i: { name: string; path: string }) => [i.name, i.path])).toEqual([
      ["Auszug 2.pdf", "Auszug 2.pdf"],
      ["Auszug.pdf", "Auszug.pdf"],
      ["Notes.md", "Notes.md"],
      ["Police 2.pdf", "Police 2.pdf"],
      ["Police.pdf", "Police.pdf"],
    ]);
    expect((await edit("GET", `${F}/trash`)).data.items.map((i: { name: string }) => i.name)).toEqual(["Notes.md", "own.txt"]);
    // Restored, a name taken gets a number.
    expect((await edit("POST", `${F}/items/${withFolder.id}/restore`)).data.item).toMatchObject({ name: "Notes 2.md", trashed: false });

    // Once: from then on nothing to do.
    const after = epoch();
    const rows = db.select().from(kbNodes).all();
    expect(flattenFolders(db, LATER)).toEqual([]);
    expect(epoch()).toBe(after);
    expect(db.select().from(kbNodes).all()).toEqual(rows);
  });

  it("leaves a family without folders alone, whatever its files", async () => {
    await edit("PUT", `${F}/upload?name=a.txt`, "a");
    const before = { epoch: epoch(), rows: db.select().from(kbNodes).all() };
    expect(flattenFolders(db, LATER)).toEqual([]);
    expect({ epoch: epoch(), rows: db.select().from(kbNodes).all() }).toEqual(before);
  });

  it("an empty folder just goes", async () => {
    const root = rootOf(db, familyId).id;
    folder("Leer", folder("Alt", root));
    expect(flattenFolders(db, LATER)).toEqual([{ familyId, files: 0, folders: 2 }]);
    expect(db.select().from(kbNodes).all().map((n) => n.id)).toEqual([root]);
  });
});
