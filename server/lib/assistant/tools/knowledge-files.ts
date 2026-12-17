// The assistant's tools for the family's files on the server (lib/knowledge/files/): listing
// folders, the trash, the *New* files and a file's earlier versions (every member), and with changes
// allowed filing them (folders, names, tags, the trash), bringing an earlier version back and
// writing notes. Everything happens at once, all of a call's changes or none, with undo steps on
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
import { addReceived, createFolder, patchNode, replaceReceived, restoreNode, restoreVersion, trashNode } from "@/lib/knowledge/files/store";
import { type NodeRow, ROOT, findNode, nodeAtPath, pathOf, rootOf, subtree } from "@/lib/knowledge/files/tree";
import { cleanHash, cleanPath, cleanTags, nameOf } from "@/lib/knowledge/input";
import { getRole } from "@/lib/families/roles";
import { parseJsonArray } from "@/lib/knowledge/documents";
import { fitting, needConfirm, opsSchema, type Tool, type ToolContext, type ToolResult, type UndoStep } from "./common";
import { requireKnowledge } from "./knowledge";
import { MAX_NOTE_BYTES, type NoteDocument, type NoteIndex, NOTE_OPS_SCHEMA, resolveNoteOps } from "./notes";

export const MAX_FILE_OPS = 50;
const DEFAULT_LIST = 100;
const MAX_LIST = 500;
/** Characters of a list's cursor at most (it holds a name). */
const MAX_CURSOR = 600;
/** Files that go to the trash in one call before the user is asked. */
const CONFIRM_TRASH = 10;

/** The assistant sees what a viewer sees. */
const AS_VIEWER = { canEdit: false };

const PHRASES = {
  en: {
    changes: {
      create_folder: (n: string) => `Created the folder “${n}”`,
      rename: (n: string) => `Renamed a file to “${n}”`,
      move: (n: string) => `Moved “${n}”`,
      tag: (n: string) => `Tagged “${n}”`,
      trash: (n: string) => `Moved “${n}” to the trash`,
      restore: (n: string) => `Restored “${n}”`,
      reviewed: (n: string) => `Marked “${n}” as looked at`,
      restore_version: (n: string) => `Brought an earlier version of “${n}” back`,
    },
    several: (n: number) => `${n} changes to the family's files`,
    note: (n: string) => `Wrote the note “${n}”`,
    notes: (n: number) => `Wrote ${n} notes`,
  },
  de: {
    changes: {
      create_folder: (n: string) => `Ordner „${n}“ angelegt`,
      rename: (n: string) => `In „${n}“ umbenannt`,
      move: (n: string) => `„${n}“ verschoben`,
      tag: (n: string) => `Tags von „${n}“ geändert`,
      trash: (n: string) => `„${n}“ in den Papierkorb gelegt`,
      restore: (n: string) => `„${n}“ wiederhergestellt`,
      reviewed: (n: string) => `„${n}“ als angesehen markiert`,
      restore_version: (n: string) => `Frühere Version von „${n}“ wiederhergestellt`,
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

/** A file or folder by its id, its document's id or its path ("" or "/": the top folder). */
function nodeOf(db: Db, familyId: string, raw: unknown, what = "item"): NodeRow {
  if (typeof raw !== "string") throw new HttpError(400, `${what} is required (an id or a path)`);
  const name = trimmed(raw);
  const document = name
    ? db.select({ nodeId: kbDocuments.nodeId }).from(kbDocuments).where(and(eq(kbDocuments.familyId, familyId), eq(kbDocuments.id, name))).get()
    : null;
  const node = name ? (findNode(db, familyId, document?.nodeId ?? name) ?? nodeAtPath(db, familyId, name.normalize("NFC"))) : rootOf(db, familyId);
  if (!node || leftOut(db, node)) throw new HttpError(404, `No file or folder "${name}" (list_knowledge_files gives the ids)`);
  return node;
}

function out(i: FileItem) {
  return {
    id: i.id,
    kind: i.kind,
    name: i.name,
    path: i.path,
    ...(i.kind === "file" ? { bytes: i.size, modified: new Date(i.mtime).toISOString().slice(0, 10), documentId: i.documentId } : {}),
    ...(i.tags.length ? { tags: i.tags } : {}),
    ...(i.isNew ? { new: true } : {}),
    ...(i.trashedAt ? { trashedAt: i.trashedAt.slice(0, 10) } : i.trashed ? { trashed: true } : {}),
  };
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

/** One op done: what it changed, and the step that undoes it (null: nothing changed). */
interface Done {
  node: NodeRow;
  undo: UndoStep | null;
}

/** Renames, moves or tags a node; the undo puts the fields back, and *New* when that went. */
function patched(db: Db, familyId: string, node: NodeRow, patch: Parameters<typeof patchNode>[3], now: Date): Done {
  const after = patchNode(db, familyId, node.id, patch, now);
  const body = {
    ...(after.name !== node.name ? { name: node.name } : {}),
    ...(after.parentId !== node.parentId ? { parentId: node.parentId } : {}),
    ...(after.tags !== node.tags ? { tags: parseJsonArray<string>(node.tags) ?? [] } : {}),
    ...(isNewNode(node) && !isNewNode(after) ? { reviewed: false } : {}),
  };
  return { node: after, undo: Object.keys(body).length ? { method: "PATCH", path: itemPath(node.id), body } : null };
}

/** Makes the folders of `path` that are missing; the undo puts the first of them in the trash. */
function makeFolders(db: Db, familyId: string, path: string, userId: string | null, now: Date): Done {
  let folder = rootOf(db, familyId);
  let first: NodeRow | null = null;
  for (const name of path.split("/").map((p) => cleanNodeName(p, "path"))) {
    const at = first ? null : nodeAtPath(db, familyId, [pathOf(db, folder), name].filter(Boolean).join("/"));
    if (at && at.kind !== "folder") throw new HttpError(409, `"${at.name}" is a file`);
    folder = at ?? createFolder(db, familyId, folder.id, name, userId, now);
    if (!at) first ??= folder;
  }
  return { node: folder, undo: first && { method: "POST", path: itemPath(first.id, "/trash") } };
}

/** Takes a node out of the trash; the undo puts it back there. */
function restored(db: Db, familyId: string, node: NodeRow, now: Date): Done {
  const after = restoreNode(db, familyId, node.id, now);
  if (!node.trashedWith) return { node: after, undo: null };
  // Back to its very place, when that isn't where it would go by itself.
  const alone = node.trashedWith === node.id;
  const moved = !alone || after.parentId !== node.parentId || after.name !== node.name;
  const body = { parentId: node.parentId, name: node.name, withParent: !alone };
  return { node: after, undo: { method: "POST", path: itemPath(node.id, "/trash"), ...(moved ? { body } : {}) } };
}

function applyOp(db: Db, familyId: string, o: Record<string, unknown>, userId: string | null, now: Date): Done {
  switch (o.op) {
    case "create_folder":
      return makeFolders(db, familyId, cleanPath(trimmed(o.path)), userId, now);
    case "rename":
      return patched(db, familyId, nodeOf(db, familyId, o.item), { name: cleanNodeName(typeof o.name === "string" ? o.name.trim() : o.name) }, now);
    case "move":
      return patched(db, familyId, nodeOf(db, familyId, o.item), { parentId: nodeOf(db, familyId, o.folder, "folder").id }, now);
    case "tag":
      if (!Array.isArray(o.tags)) throw new HttpError(400, "tags must be a list of strings");
      return patched(db, familyId, nodeOf(db, familyId, o.item), { tags: cleanTags(o.tags) }, now);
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
      throw new HttpError(400, "op must be create_folder, rename, move, tag, trash, restore, reviewed or restore_version");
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
    byPath: (path) => document(nodeAtPath(db, familyId, path)),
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

export const knowledgeFileTools: Record<string, Tool> = {
  list_knowledge_files: {
    needsKnowledge: true,
    needsFilesOnServer: true,
    spec: {
      name: "list_knowledge_files",
      description:
        "Lists the family's document files and folders: a folder's contents (folder; none: the top folder), or with name every file and folder whose name holds it, with new the files imported from the inbox that nobody has looked at yet, with trash what is in the trash, or with versions the contents a file has had in the last 30 days. Each file or folder with its id, path, tags, date and, for a file, the documentId for read_knowledge (its text may not be read yet). To find something by what it says use search_knowledge.",
      parameters: {
        type: "object",
        properties: {
          folder: { type: "string", description: 'A folder\'s path ("Versicherungen/Auto") or id' },
          name: { type: "string", description: "Part of a file's or folder's name, in all folders" },
          new: { type: "boolean", description: "true: only new files, in all folders" },
          trash: { type: "boolean", description: "true: what is in the trash" },
          versions: { type: "string", description: "A file (id, path or documentId): its current and earlier versions, the latest first, each with when and by whom it was written" },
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
      const name = trimmed(args.name);
      const page = { cursor: typeof args.cursor === "string" && args.cursor ? args.cursor : null, limit };
      if (name || args.new === true) {
        const { items, total } = findFiles(ctx.db, ctx.familyId, { name, isNew: args.new === true, limit }, AS_VIEWER);
        const files = fitting({}, items.map(out));
        return {
          result: { files, ...(files.length < total ? { more: total - files.length, note: "Give more of the name." } : {}) },
          summary: `${total} ${total === 1 ? "file" : "files"}`,
        };
      }
      const list = (p: typeof page) =>
        args.trash === true
          ? trashOf(ctx.db, ctx.familyId, AS_VIEWER, p)
          : childrenOf(ctx.db, ctx.familyId, nodeOf(ctx.db, ctx.familyId, args.folder ?? "", "folder").id, AS_VIEWER, p);
      let found = list(page);
      const fits = fitting({ nextCursor: "x".repeat(MAX_CURSOR) }, found.items.map(out)).length;
      // Fewer, so that the cursor goes on right after the last one shown.
      if (fits < found.items.length) found = list({ ...page, limit: fits });
      return {
        result: { files: found.items.map(out), ...(found.nextCursor ? { nextCursor: found.nextCursor } : {}) },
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
        'Files the family\'s documents: makes folders, renames, moves and tags files or folders, puts them in the trash (kept for 30 days) or back, marks new ones as looked at, brings an earlier version of a file back. ops, in order: {"op": "create_folder", "path": "Versicherungen/Auto"}, {"op": "rename", "item", "name": with the extension}, {"op": "move", "item", "folder": a path or id, "" for the top folder}, {"op": "tag", "item", "tags": all tags it has then}, {"op": "trash", "item"}, {"op": "restore", "item"}, {"op": "reviewed", "item"}, {"op": "restore_version", "item", "version": from list_knowledge_files with versions; the current one is kept as an earlier version}. item is an id or path from list_knowledge_files, or a documentId. All of them happen or, when one can\'t, none. The user can undo it.',
      parameters: opsSchema({
        type: "object",
        properties: {
          op: { type: "string", enum: ["create_folder", "rename", "move", "tag", "trash", "restore", "reviewed", "restore_version"] },
          item: { type: "string", description: "The file or folder: its id, path or documentId" },
          path: { type: "string", description: "create_folder: the new folder's path" },
          name: { type: "string", description: "rename: the new name" },
          folder: { type: "string", description: "move: where to" },
          tags: { type: "array", items: { type: "string" }, description: "tag: replaces its tags" },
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
      const { done, items } = ctx.db.transaction(
        (tx) => {
          const db = tx as unknown as Db;
          let trashing = 0;
          const done = ops.map((raw, i) => {
            const o = (raw && typeof raw === "object" ? raw : {}) as Record<string, unknown>;
            try {
              if (o.op === "trash") {
                trashing += subtree(db, nodeOf(db, ctx.familyId, o.item).id).filter((r) => r.kind === "file" && !r.trashedWith).length;
                if (trashing > CONFIRM_TRASH) needConfirm(args, `This puts more than ${CONFIRM_TRASH} files in the trash.`);
              }
              return { op: o.op as FileOp, ...applyOp(db, ctx.familyId, o, ctx.userId ?? null, now) };
            } catch (err) {
              if (err instanceof HttpError) throw new HttpError(err.status, `ops[${i}]: ${err.message}`);
              throw err;
            }
          });
          return { done, items: done.map((d) => out(itemOf(db, findNode(db, ctx.familyId, d.node.id)!, AS_VIEWER))) };
        },
        { behavior: "immediate" },
      );
      const phrases = PHRASES[ctx.lang];
      const summary = done.length === 1 ? phrases.changes[done[0].op](done[0].node.name) : phrases.several(done.length);
      const undo = done.flatMap((d) => (d.undo ? [d.undo] : [])).reverse();
      return {
        result: { files: fitting({}, items) },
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
        'Creates or changes the family\'s notes: Markdown (or text) files among its documents. They are written at once (all of a call\'s or none), and the user can undo it. ops, in order: {"op": "create", "path": "Notes/Car.md" (".md" is added when missing, folders are made), "content": Markdown, "tags"?}; {"op": "update", "documentId" (from search_knowledge / read_knowledge) or "path", then one of "content" (the whole new text), "append" (added at the end) or "replace": [{"find": a passage exactly as in the note, once, "with": its new text}], and/or "tags" (replace its tags)}. Only .md, .markdown and .txt notes can be changed; read one before you change it.',
      parameters: NOTE_OPS_SCHEMA,
    },
    async run(args, ctx) {
      requireEditor(ctx);
      const ops = resolveNoteOps(serverNotes(ctx.db, ctx.familyId), args.ops);
      const now = ctx.now?.() ?? new Date();
      const temps: (TempFile | null)[] = [];
      try {
        for (const op of ops) {
          if (op.op === "create") op.path.split("/").forEach((part) => cleanNodeName(part, "path"));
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
                const folder = op.path.slice(0, Math.max(0, op.path.lastIndexOf("/")));
                // Undone folder by folder: a note's new folders go with it only if it made them.
                const made = folder ? makeFolders(db, ctx.familyId, folder, ctx.userId ?? null, now) : null;
                const parentId = made?.node.id ?? ROOT;
                node = addReceived(db, ctx.familyId, temp!, { parentId, name: nameOf(op.path), tags: op.tags }, ctx.userId ?? null, now).node;
                undo.push(made?.undo ?? { method: "POST", path: itemPath(node.id, "/trash") });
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
              return { path: op.path, id: node.id, documentId: doc?.id ?? entryOf(db, node.id)!.id };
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
