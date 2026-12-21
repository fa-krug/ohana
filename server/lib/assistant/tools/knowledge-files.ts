// The assistant's tools for the family's files on the server (lib/knowledge/files/): listing the
// files (by name, by tag), the family's tags, the trash, the *New* files and a file's earlier
// versions (every member), and with changes allowed filing them (names, tags, whose they are, the trash), the
// family's tags as a whole (added, renamed or removed on every file: lib/knowledge/tags.ts, as the
// settings do), bringing an earlier version back and writing notes. There are no folders: tags
// sort the files. Everything happens at once, all of a call's changes or none, with undo steps on
// the family API. What an editor left out of the knowledge base isn't there for the assistant,
// whoever asks.
// Offered only when the files are on the server (ToolContext.filesOnServer); with a folder linked
// on the device instead, notes are the app's to write (notes.ts, edit_knowledge_notes).

import { readFileSync } from "node:fs";
import { and, eq } from "drizzle-orm";
import { HttpError } from "@/lib/api/http";
import { localMoment } from "@/lib/chores/badge";
import type { Db } from "@/lib/db";
import { kbDocuments } from "@/lib/db/schema";
import { type TempFile, blobPath, discardTemp, receive } from "@/lib/knowledge/files/blobs";
import { entryOf, storeFileText } from "@/lib/knowledge/files/entries";
import { type FileItem, childrenOf, findFiles, isNewNode, itemOf, trashOf, versionsOf } from "@/lib/knowledge/files/items";
import { cleanNodeName } from "@/lib/knowledge/files/names";
import { addReceived, patchNode, replaceReceived, restoreNode, restoreVersion, trashNode } from "@/lib/knowledge/files/store";
import { type NodeRow, ROOT, findNode, nodeAtPath } from "@/lib/knowledge/files/tree";
import { cleanHash, cleanTags, nameOf } from "@/lib/knowledge/input";
import { familyNames } from "@/lib/families/people";
import { getRole } from "@/lib/families/roles";
import { TAG_COLORS, cleanTagColor, setTagColor } from "@/lib/knowledge/tag-colors";
import { cleanPeople, documentPeopleIds, listTags, parseJsonArray, setDocumentPeople } from "@/lib/knowledge/documents";
import { addFamilyTag, existingTag, newTag, retagFamily } from "@/lib/knowledge/tags";
import { fitting, MAX_TOOL_RESULT, needConfirm, opsSchema, type Tool, type ToolContext, type ToolResult, type UndoStep } from "./common";
import { requireKnowledge } from "./knowledge";
import { MAX_NOTE_BYTES, type NoteDocument, type NoteIndex, NOTE_OPS_SCHEMA, resolveNoteOps } from "./notes";

export const MAX_FILE_OPS = 50;
const DEFAULT_LIST = 100;
const MAX_LIST = 500;
/** Characters of a list's cursor at most (it holds a name). */
const MAX_CURSOR = 600;
/** Files that go to the trash, or whose tags a rename or removal of a tag changes, in one call
 *  before the user is asked. */
const CONFIRM_TRASH = 10;

/** The assistant sees what a viewer sees. */
const AS_VIEWER = { canEdit: false };

const PHRASES = {
  en: {
    changes: {
      rename: (n: string) => `Renamed a file to “${n}”`,
      tag: (n: string) => `Tagged “${n}”`,
      people: (n: string) => `Changed whose “${n}” is`,
      trash: (n: string) => `Moved “${n}” to the trash`,
      restore: (n: string) => `Restored “${n}”`,
      reviewed: (n: string) => `Marked “${n}” as looked at`,
      restore_version: (n: string) => `Brought an earlier version of “${n}” back`,
      add_tag: (t: string) => `Added the tag “${t}”`,
      rename_tag: (t: string, n: string) => `Renamed the tag “${t}” to “${n}”`,
      remove_tag: (t: string) => `Removed the tag “${t}”`,
      color_tag: (t: string, c: string) => (c ? `Colored the tag “${t}” ${c}` : `Took the color off the tag “${t}”`),
    },
    several: (n: number) => `${n} changes to the family's files`,
    note: (n: string) => `Wrote the note “${n}”`,
    notes: (n: number) => `Wrote ${n} notes`,
  },
  de: {
    changes: {
      rename: (n: string) => `In „${n}“ umbenannt`,
      tag: (n: string) => `Tags von „${n}“ geändert`,
      people: (n: string) => `Personen von „${n}“ geändert`,
      trash: (n: string) => `„${n}“ in den Papierkorb gelegt`,
      restore: (n: string) => `„${n}“ wiederhergestellt`,
      reviewed: (n: string) => `„${n}“ als angesehen markiert`,
      restore_version: (n: string) => `Frühere Version von „${n}“ wiederhergestellt`,
      add_tag: (t: string) => `Tag „${t}“ hinzugefügt`,
      rename_tag: (t: string, n: string) => `Tag „${t}“ in „${n}“ umbenannt`,
      remove_tag: (t: string) => `Tag „${t}“ entfernt`,
      color_tag: (t: string, c: string) => (c ? `Tag „${t}“ ${COLOR_DE[c] ?? c} gefärbt` : `Farbe von Tag „${t}“ entfernt`),
    },
    several: (n: number) => `${n} Änderungen an den Dateien der Familie`,
    note: (n: string) => `Notiz „${n}“ geschrieben`,
    notes: (n: number) => `${n} Notizen geschrieben`,
  },
};

type FileOp = keyof (typeof PHRASES)["en"]["changes"];

function requireFiles(ctx: ToolContext): void {
  requireKnowledge(ctx);
  if (!ctx.filesOnServer) throw new HttpError(403, "The family's files aren't on the server");
}

/** Changes are an editor's, checked again as the tool runs, and never an agent token's: it may read
 *  the family's files, not change them (lib/auth/token-scope.ts). */
function requireEditor(ctx: ToolContext): void {
  requireFiles(ctx);
  if (ctx.agent) throw new HttpError(403, "An AI agent can't change the family's files: the user does that in the app");
  if (getRole(ctx.db, ctx.familyId, ctx.userId!) !== "editor") throw new HttpError(403, "The user can only view this family");
}

const trimmed = (v: unknown) => (typeof v === "string" ? v.trim().replace(/^\/+|\/+$/g, "") : "");

const leftOut = (db: Db, node: NodeRow) => entryOf(db, node.id)?.status === "excluded";

/** A file by its id, its document's id or its name. */
function nodeOf(db: Db, familyId: string, raw: unknown, what = "item"): NodeRow {
  const name = trimmed(raw);
  if (!name) throw new HttpError(400, `${what} is required (an id or a name)`);
  const document = db.select({ nodeId: kbDocuments.nodeId }).from(kbDocuments).where(and(eq(kbDocuments.familyId, familyId), eq(kbDocuments.id, name))).get();
  const node = findNode(db, familyId, document?.nodeId ?? name) ?? nodeAtPath(db, familyId, name.normalize("NFC"));
  if (!node || node.parentId === null || leftOut(db, node)) throw new HttpError(404, `No file "${name}" (list_knowledge_files gives the ids)`);
  return node;
}

function out(i: FileItem, people: string[] = []) {
  return {
    id: i.id,
    name: i.name,
    bytes: i.size,
    modified: new Date(i.mtime).toISOString().slice(0, 10),
    documentId: i.documentId,
    ...(i.tags.length ? { tags: i.tags } : {}),
    ...(people.length ? { people } : {}),
    ...(i.isNew ? { new: true } : {}),
    ...(i.trashedAt ? { trashedAt: i.trashedAt.slice(0, 10) } : i.trashed ? { trashed: true } : {}),
  };
}

/** Files for the model, each with whose it is (its document's people, by name). */
function outs(db: Db, familyId: string, items: FileItem[]) {
  const ids = items.flatMap((i) => (i.documentId ? [i.documentId] : []));
  const people = ids.length ? documentPeopleIds(db, ids) : new Map<string, string[]>();
  const names = people.size ? new Map(familyNames(db, familyId).map((p) => [p.id, p.name])) : new Map<string, string>();
  return items.map((i) => out(i, (people.get(i.documentId ?? "") ?? []).flatMap((p) => names.get(p) ?? [])));
}

/** Members named by id or name (case ignored), in order: their ids, checked as the edit view's. */
function memberIds(db: Db, familyId: string, v: unknown): string[] {
  if (!Array.isArray(v) || v.some((p) => typeof p !== "string")) throw new HttpError(400, "people must be a list of names or ids ([] for nobody)");
  const members = familyNames(db, familyId);
  const ids = (v as string[]).map((raw) => {
    const s = raw.trim();
    const byId = members.find((m) => m.id === s);
    if (byId) return byId.id;
    const named = members.filter((m) => m.name.toLocaleLowerCase() === s.toLocaleLowerCase());
    if (named.length === 1) return named[0].id;
    if (named.length > 1) throw new HttpError(400, `Several members are called "${s}"`);
    throw new HttpError(400, `"${s}" isn't a member of the family (members: ${members.map((m) => m.name).join(", ")})`);
  });
  return cleanPeople(db, familyId, ids);
}

const itemPath = (id: string, action = "") => `/knowledge/files/items/${encodeURIComponent(id)}${action}`;

/** The step that gives a file back the contents it had with `hash`. */
const versionBack = (id: string, hash: string): UndoStep => ({ method: "POST", path: itemPath(id, `/versions/${hash}/restore`) });

/** On the server's clock ("2026-11-02 14:10"). */
function clock(at: string | number): string {
  const { day, time } = localMoment(new Date(at));
  return `${day} ${time}`;
}

/** A file's contents now and before, for the model. */
function listVersions(db: Db, familyId: string, node: NodeRow): ToolResult {
  const { current, versions } = versionsOf(db, familyId, node.id, AS_VIEWER);
  const file = out(itemOf(db, node, AS_VIEWER));
  const all = [current, ...versions].map((v) => ({
    version: v.hash,
    ...(v.replacedAt ? { replaced: clock(v.replacedAt) } : { current: true }),
    written: clock(v.writtenAt ?? v.mtime),
    ...(v.author ? { by: v.author.name } : {}),
    bytes: v.size,
  }));
  return { result: { file, versions: fitting({ file }, all) }, summary: `${all.length} ${all.length === 1 ? "version" : "versions"}` };
}

/** One op on a file done: what it changed, and the step that undoes it (null: nothing changed). */
interface Done {
  node: NodeRow;
  undo: UndoStep | null;
}

/** One op on the family's tags done: the steps that undo it (in the order done), the files it
 *  changed and the linked folders' documents that keep the tag. */
interface TagsDone {
  undo: UndoStep[];
  files: string[];
  kept: number;
}

const TAGS = "/knowledge/tags";

const COLOR_DE: Record<string, string> = { gray: "grau", green: "grün", purple: "lila", blue: "blau", yellow: "gelb", red: "rot", orange: "orange" };

/** add_tag, rename_tag, remove_tag, color_tag (as POST /knowledge/tags, …/rename, …/remove, …/color).
 *  Undone by giving each changed file its tags back, the family's list its entry (and color) back, a
 *  new tag taken off again, and a color set back. */
function applyTagOp(db: Db, familyId: string, o: Record<string, unknown>, now: Date): TagsDone & { words: [string, string] } {
  if (o.op === "color_tag") {
    const tag = existingTag(o.tag, "tag");
    const color = cleanTagColor(o.color ?? null);
    const { before } = setTagColor(db, familyId, tag, color, now);
    return { words: [tag, color ?? ""], undo: before === color ? [] : [{ method: "POST", path: `${TAGS}/color`, body: { tag, color: before } }], files: [], kept: 0 };
  }
  if (o.op === "add_tag") {
    const tag = newTag(o.tag, "tag");
    const { added } = addFamilyTag(db, familyId, tag, now);
    return { words: [tag, ""], undo: added ? [{ method: "POST", path: `${TAGS}/remove`, body: { tag } }] : [], files: [], kept: 0 };
  }
  const from = existingTag(o.tag, "tag");
  const to = o.op === "rename_tag" ? newTag(o.name, "name") : null;
  const done = retagFamily(db, familyId, from, to, now);
  if (!done.files.length && !done.unlisted && !done.kept && to !== from) {
    throw new HttpError(404, `No file has the tag "${from}" (list_knowledge_files with tags lists them, exactly as written)`);
  }
  const undo: UndoStep[] = done.files.map((f) => ({ method: "PATCH", path: itemPath(f.id), body: { tags: f.tags } }));
  if (done.unlisted) undo.push({ method: "POST", path: TAGS, body: { tag: done.unlisted } });
  // Replayed last (the steps go in reverse): once the tag is back on its files and the list.
  if (done.unlisted && done.unlistedColor) undo.unshift({ method: "POST", path: `${TAGS}/color`, body: { tag: done.unlisted, color: done.unlistedColor } });
  return { words: [from, to ?? ""], undo, files: done.files.map((f) => f.id), kept: done.kept };
}

const TAG_OPS = new Set(["add_tag", "rename_tag", "remove_tag", "color_tag"]);

/** Renames or tags a file; the undo puts the fields back, and *New* when that went. */
function patched(db: Db, familyId: string, node: NodeRow, patch: Parameters<typeof patchNode>[3], now: Date): Done {
  const after = patchNode(db, familyId, node.id, patch, now);
  const body = {
    ...(after.name !== node.name ? { name: node.name } : {}),
    ...(after.tags !== node.tags ? { tags: parseJsonArray<string>(node.tags) ?? [] } : {}),
    ...(isNewNode(node) && !isNewNode(after) ? { reviewed: false } : {}),
  };
  return { node: after, undo: Object.keys(body).length ? { method: "PATCH", path: itemPath(node.id), body } : null };
}

/** Sets whose a file is (its document's people, as the edit view does); the undo gives it back the
 *  people it had, and to a document whose people the card had given, the card's say again. */
function withPeople(db: Db, familyId: string, node: NodeRow, people: string[], now: Date): Done {
  const entry = entryOf(db, node.id);
  if (!entry) throw new HttpError(404, `No document for "${node.name}"`);
  if (node.trashedWith) throw new HttpError(409, `"${node.name}" is in the trash: restore it first`);
  const before = documentPeopleIds(db, [entry.id]).get(entry.id) ?? [];
  if (entry.peopleEdited && before.join() === people.join()) return { node, undo: null };
  setDocumentPeople(db, familyId, entry.id, people, now);
  const body = { people: before, ...(entry.peopleEdited ? {} : { peopleEdited: false }) };
  return { node, undo: { method: "PATCH", path: `/knowledge/documents/${encodeURIComponent(entry.id)}`, body } };
}

/** Takes a file out of the trash; the undo puts it back there, under the name it had there (a
 *  taken one gets a number as it comes back). */
function restored(db: Db, familyId: string, node: NodeRow, now: Date): Done {
  const after = restoreNode(db, familyId, node.id, now);
  if (!node.trashedWith) return { node: after, undo: null };
  const body = after.name !== node.name ? { body: { parentId: ROOT, name: node.name } } : {};
  return { node: after, undo: { method: "POST", path: itemPath(node.id, "/trash"), ...body } };
}

function applyOp(db: Db, familyId: string, o: Record<string, unknown>, userId: string | null, now: Date): Done {
  switch (o.op) {
    case "rename":
      return patched(db, familyId, nodeOf(db, familyId, o.item), { name: cleanNodeName(typeof o.name === "string" ? o.name.trim() : o.name) }, now);
    case "tag":
      if (!Array.isArray(o.tags)) throw new HttpError(400, "tags must be a list of strings");
      return patched(db, familyId, nodeOf(db, familyId, o.item), { tags: cleanTags(o.tags) }, now);
    case "people":
      return withPeople(db, familyId, nodeOf(db, familyId, o.item), memberIds(db, familyId, o.people), now);
    case "reviewed":
      return patched(db, familyId, nodeOf(db, familyId, o.item), { reviewed: true }, now);
    case "trash": {
      const node = nodeOf(db, familyId, o.item);
      const after = trashNode(db, familyId, node.id, now);
      return { node: after, undo: node.trashedWith ? null : { method: "POST", path: itemPath(node.id, "/restore") } };
    }
    case "restore":
      return restored(db, familyId, nodeOf(db, familyId, o.item), now);
    case "restore_version": {
      const node = nodeOf(db, familyId, o.item);
      const after = restoreVersion(db, familyId, node.id, cleanHash(o.version, "version"), userId, now);
      return { node: after, undo: after.hash === node.hash ? null : versionBack(node.id, node.hash!) };
    }
    default:
      throw new HttpError(400, "op must be rename, tag, people, trash, restore, reviewed, restore_version, add_tag, rename_tag, remove_tag or color_tag");
  }
}

// ---- notes ----

/** The family's notes as edit ops see them: the text comes from the file itself. */
export function serverNotes(db: Db, familyId: string): NoteIndex {
  const document = (node: NodeRow | null): NoteDocument | null => {
    const entry = node?.kind === "file" && !node.trashedWith ? entryOf(db, node.id) : null;
    if (!node || !entry) return null;
    return {
      id: entry.id,
      path: entry.path,
      name: node.name,
      hash: node.hash!,
      size: node.size,
      status: entry.status,
      // A larger one isn't read: its size says it can't be edited.
      pages: node.size > MAX_NOTE_BYTES ? [""] : textOf(familyId, node.hash!),
    };
  };
  return {
    byId: (id) => {
      const row = db.select({ nodeId: kbDocuments.nodeId }).from(kbDocuments).where(and(eq(kbDocuments.familyId, familyId), eq(kbDocuments.id, id))).get();
      return document(row ? (row.nodeId ? findNode(db, familyId, row.nodeId) : null) : id === ROOT ? null : findNode(db, familyId, id));
    },
    // Files have names, not paths: "Notes/Car.md" is the note "Car.md" (tagged "Notes").
    byPath: (path) => document(nodeAtPath(db, familyId, nameOf(path))),
  };
}

/** A text file's contents as its one page; null when it isn't UTF-8. */
function textOf(familyId: string, hash: string): string[] | null {
  try {
    return [new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(readFileSync(blobPath(familyId, hash)))];
  } catch {
    return null;
  }
}

/** The notes' arguments (notes.ts), a note named by its name. */
const SERVER_NOTE_OPS_SCHEMA = (() => {
  const schema = structuredClone(NOTE_OPS_SCHEMA);
  schema.properties.ops.items.properties.path.description = 'The note\'s name, e.g. "Car.md"';
  schema.properties.ops.items.properties.tags.description = "Its tags";
  return schema;
})();

export const knowledgeFileTools: Record<string, Tool> = {
  list_knowledge_files: {
    needsKnowledge: true,
    needsFilesOnServer: true,
    spec: {
      name: "list_knowledge_files",
      description:
        "Lists the family's document files, sorted by tags: all of them by name, or with name those whose name holds it, with tag those that have the tag, with new the files imported from the inbox that nobody has looked at yet, with trash what is in the trash, or with versions the contents a file has had in the last 30 days. Each file with its id, name, tags, whose it is (people), date and the documentId for read_knowledge (its text may not be read yet). With tags: the family's tags instead, each with how many documents have it (0: added to the family's list, no file has it yet), most used first. To find something by what it says use search_knowledge.",
      parameters: {
        type: "object",
        properties: {
          name: { type: "string", description: "Part of a file's name" },
          tag: { type: "string", description: 'Only files with this tag ("Versicherung")' },
          new: { type: "boolean", description: "true: only new files" },
          trash: { type: "boolean", description: "true: what is in the trash" },
          versions: { type: "string", description: "A file (id, path or documentId): its current and earlier versions, the latest first, each with when and by whom it was written" },
          tags: { type: "boolean", description: "true: the family's tags (not files)" },
          cursor: { type: "string", description: "The nextCursor of the list before, for the rest of it" },
          limit: { type: "integer", minimum: 1, maximum: MAX_LIST, description: `At most (default ${DEFAULT_LIST})` },
        },
      },
    },
    async run(args, ctx) {
      requireFiles(ctx);
      const limit = Number(args.limit ?? DEFAULT_LIST);
      if (!Number.isInteger(limit) || limit < 1 || limit > MAX_LIST) throw new HttpError(400, `limit must be 1–${MAX_LIST}`);
      if (args.versions) return listVersions(ctx.db, ctx.familyId, nodeOf(ctx.db, ctx.familyId, args.versions, "versions"));
      if (args.tags === true) {
        const all = listTags(ctx.db, ctx.familyId);
        const tags = fitting({}, all);
        return { result: { tags, ...(tags.length < all.length ? { more: all.length - tags.length } : {}) }, summary: `${all.length} ${all.length === 1 ? "tag" : "tags"}` };
      }
      const name = trimmed(args.name);
      const tag = typeof args.tag === "string" ? args.tag.normalize("NFC").trim() : "";
      const page = { cursor: typeof args.cursor === "string" && args.cursor ? args.cursor : null, limit };
      if (name || tag || args.new === true) {
        const { items, total } = findFiles(ctx.db, ctx.familyId, { name, tag, isNew: args.new === true, limit }, AS_VIEWER);
        const files = fitting({}, outs(ctx.db, ctx.familyId, items));
        return {
          result: { files, ...(files.length < total ? { more: total - files.length, note: name ? "Give more of the name." : "Give a name too." } : {}) },
          summary: `${total} ${total === 1 ? "file" : "files"}`,
        };
      }
      const list = (p: typeof page) =>
        args.trash === true
          ? trashOf(ctx.db, ctx.familyId, AS_VIEWER, p)
          : childrenOf(ctx.db, ctx.familyId, ROOT, AS_VIEWER, p);
      let found = list(page);
      const fits = fitting({ nextCursor: "x".repeat(MAX_CURSOR) }, outs(ctx.db, ctx.familyId, found.items)).length;
      // Fewer, so that the cursor goes on right after the last one shown.
      if (fits < found.items.length) found = list({ ...page, limit: fits });
      return {
        result: { files: outs(ctx.db, ctx.familyId, found.items), ...(found.nextCursor ? { nextCursor: found.nextCursor } : {}) },
        summary: `${found.items.length} ${found.items.length === 1 ? "file" : "files"}`,
      };
    },
  },

  change_knowledge_files: {
    write: true,
    notForAgents: true,
    needsKnowledge: true,
    needsFilesOnServer: true,
    spec: {
      name: "change_knowledge_files",
      description:
        'Files the family\'s documents: renames and tags files (tags sort them), sets whose a file is (its people, as the edit view does), puts them in the trash (kept for 30 days) or back, marks new ones as looked at, brings an earlier version of a file back, and changes the family\'s tags as a whole. ops, in order: {"op": "rename", "item", "name": with the extension}, {"op": "tag", "item", "tags": all tags it has then}, {"op": "people", "item", "people": whose it is then, family members\' names or ids in order ([]: nobody); a new summary no longer changes them}, {"op": "trash", "item"}, {"op": "restore", "item"}, {"op": "reviewed", "item"}, {"op": "restore_version", "item", "version": from list_knowledge_files with versions; the current one is kept as an earlier version}; the family\'s tags: {"op": "add_tag", "tag"} adds a tag to the family\'s list before any file has it, {"op": "rename_tag", "tag", "name"} renames it on every file (the trash too) and the list, a file that has name already just loses tag, {"op": "remove_tag", "tag"} takes it off every file and the list, {"op": "color_tag", "tag", "color": gray | green | purple | blue | yellow | red | orange | null} gives the tag its color (Finder and Files show it; null: none); tag exactly as list_knowledge_files with tags gives it (documents read only from a device keep theirs: kept). item is an id or name from list_knowledge_files, or a documentId. All of them happen or, when one can\'t, none. The user can undo it.',
      parameters: opsSchema({
        type: "object",
        properties: {
          op: { type: "string", enum: ["rename", "tag", "people", "trash", "restore", "reviewed", "restore_version", "add_tag", "rename_tag", "remove_tag", "color_tag"] },
          item: { type: "string", description: "The file: its id, name or documentId" },
          name: { type: "string", description: "rename: the file's new name; rename_tag: the tag's new name" },
          tag: { type: "string", description: "add_tag, rename_tag, remove_tag, color_tag: the tag" },
          color: { type: ["string", "null"], enum: [...TAG_COLORS, null], description: "color_tag: the tag's color, null: none" },
          tags: { type: "array", items: { type: "string" }, description: "tag: replaces its tags" },
          people: { type: "array", items: { type: "string" }, description: "people: replaces whose it is (members' names or ids)" },
          version: { type: "string", description: "restore_version: which one" },
        },
        required: ["op"],
      }),
    },
    async run(args, ctx) {
      requireEditor(ctx);
      const ops = args.ops;
      if (!Array.isArray(ops) || !ops.length || ops.length > MAX_FILE_OPS) {
        throw new HttpError(400, `ops must be a list of 1 to ${MAX_FILE_OPS} changes`);
      }
      const now = ctx.now?.() ?? new Date();
      const { done, items, tags } = ctx.db.transaction(
        (tx) => {
          const db = tx as unknown as Db;
          let trashing = 0;
          let retagged = 0;
          const done = ops.map((raw, i) => {
            const o = (raw && typeof raw === "object" ? raw : {}) as Record<string, unknown>;
            try {
              if (TAG_OPS.has(o.op as string)) {
                const { words, ...tagsDone } = applyTagOp(db, ctx.familyId, o, now);
                retagged += tagsDone.files.length;
                if (retagged > CONFIRM_TRASH) needConfirm(args, `This changes the tags of more than ${CONFIRM_TRASH} files.`);
                return { op: o.op as FileOp, words, ...tagsDone };
              }
              if (o.op === "trash") {
                if (!nodeOf(db, ctx.familyId, o.item).trashedWith) trashing++;
                if (trashing > CONFIRM_TRASH) needConfirm(args, `This puts more than ${CONFIRM_TRASH} files in the trash.`);
              }
              const { node, undo } = applyOp(db, ctx.familyId, o, ctx.userId ?? null, now);
              return { op: o.op as FileOp, words: [node.name, ""] as [string, string], undo: undo ? [undo] : [], files: [node.id], kept: 0 };
            } catch (err) {
              if (err instanceof HttpError) throw new HttpError(err.status, `ops[${i}]: ${err.message}`);
              throw err;
            }
          });
          // Each op's files as the assistant sees them: left-out ones aren't there for it.
          const items = outs(
            db,
            ctx.familyId,
            done.flatMap((d) => d.files).flatMap((id) => {
              const node = findNode(db, ctx.familyId, id)!;
              return leftOut(db, node) ? [] : [itemOf(db, node, AS_VIEWER)];
            }),
          );
          return { done, items, tags: done.some((d) => TAG_OPS.has(d.op)) ? listTags(db, ctx.familyId) : null };
        },
        { behavior: "immediate" },
      );
      const phrases = PHRASES[ctx.lang];
      const summary = done.length === 1 ? phrases.changes[done[0].op](...done[0].words) : phrases.several(done.length);
      const undo = done.flatMap((d) => d.undo).reverse();
      const kept = done.reduce((n, d) => n + d.kept, 0);
      const head = tags ? { tags: fitting({}, tags, MAX_TOOL_RESULT / 2), ...(kept ? { kept } : {}) } : {};
      return {
        result: { files: fitting(head, items), ...head },
        summary,
        ...(undo.length ? { change: { kind: "knowledge", summary, undo } } : {}),
      };
    },
  },

  write_knowledge_notes: {
    write: true,
    notForAgents: true,
    needsKnowledge: true,
    needsFilesOnServer: true,
    spec: {
      name: "write_knowledge_notes",
      description:
        'Creates or changes the family\'s notes: Markdown (or text) files among its documents. They are written at once (all of a call\'s or none), and the user can undo it. ops, in order: {"op": "create", "path": the note\'s name, "Car.md" (".md" is added when missing), "content": Markdown, "tags"?}; {"op": "update", "documentId" (from search_knowledge / read_knowledge) or "path" (its name), then one of "content" (the whole new text), "append" (added at the end) or "replace": [{"find": a passage exactly as in the note, once, "with": its new text}], and/or "tags" (replace its tags)}. Only .md, .markdown and .txt notes can be changed; read one before you change it.',
      parameters: SERVER_NOTE_OPS_SCHEMA,
    },
    async run(args, ctx) {
      requireEditor(ctx);
      const ops = resolveNoteOps(serverNotes(ctx.db, ctx.familyId), args.ops);
      const now = ctx.now?.() ?? new Date();
      const temps: (TempFile | null)[] = [];
      try {
        for (const op of ops) {
          if (op.op === "create") cleanNodeName(nameOf(op.path), "path");
          temps.push(op.op === "update" && op.change === "tags" ? null : await receive(ctx.familyId, [Buffer.from(op.content, "utf8")]));
        }
        const { undo, results } = ctx.db.transaction(
          (tx) => {
            const db = tx as unknown as Db;
            const undo: UndoStep[] = [];
            const results = ops.map((op, i) => {
              const temp = temps[i];
              let node: NodeRow;
              if (op.op === "create") {
                // A path's folders ("Notes/Car.md") become the note's tags, after those given.
                const folder = op.path.slice(0, Math.max(0, op.path.lastIndexOf("/")));
                node = addReceived(db, ctx.familyId, temp!, { name: nameOf(op.path), folder, tags: op.tags }, ctx.userId ?? null, now).node;
                undo.push({ method: "POST", path: itemPath(node.id, "/trash") });
              } else {
                node = findNode(db, ctx.familyId, db.select({ nodeId: kbDocuments.nodeId }).from(kbDocuments).where(eq(kbDocuments.id, op.documentId)).get()!.nodeId!)!;
                if (temp && temp.hash !== node.hash) {
                  node = replaceReceived(db, ctx.familyId, node.id, temp, { base: op.baseHash }, ctx.userId ?? null, now);
                  undo.push(versionBack(node.id, op.baseHash));
                }
                if (op.tags) {
                  const tagged = patched(db, ctx.familyId, node, { tags: op.tags }, now);
                  node = tagged.node;
                  if (tagged.undo) undo.push(tagged.undo);
                }
              }
              // The text is known: it can be searched without a device reading the file.
              const doc = temp ? storeFileText(db, ctx.familyId, node.id, { hash: node.hash!, reader: 1, pages: [op.content.normalize("NFC")], reread: false, scansChecked: false }, now) : null;
              return { path: node.name, id: node.id, documentId: doc?.id ?? entryOf(db, node.id)!.id };
            });
            return { undo: undo.reverse(), results };
          },
          { behavior: "immediate" },
        );
        const phrases = PHRASES[ctx.lang];
        const summary = ops.length === 1 ? phrases.note(ops[0].title) : phrases.notes(ops.length);
        return { result: { notes: results }, summary, ...(undo.length ? { change: { kind: "knowledge", summary, undo } } : {}) };
      } finally {
        for (const temp of temps) if (temp) await discardTemp(temp);
      }
    },
  },
};
