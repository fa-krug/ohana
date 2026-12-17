// Changing the family's files (editors): every function is one immediate transaction that checks
// what it needs, writes, and gives each node it changed the next number of the family's counter
// (changes.ts), so `/changes` tells every device. The documents (entries.ts) follow in the same
// transaction. Given a transaction (the assistant's several changes at once), it runs inside it.

import { randomUUID } from "node:crypto";
import { and, eq, inArray, lt, max, sql } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { kbDocuments, kbFilesState, kbNodes, kbNodeTombstones, kbPageScans, kbVersions } from "@/lib/db/schema";
import { HttpError } from "@/lib/api/http";
import { parseJsonArray } from "../documents";
import { deleteScanFiles, scanPaths } from "../scan-files";
import { collectBlobs, discardTemp, diskFull, hasBlob, placeBlob, type TempFile } from "./blobs";
import { bumpNodes, takeChanges, type FilesTx } from "./changes";
import { addEntry, documentAtPath, dropLeftover, entryContentsChanged, knownDocument, updateEntry } from "./entries";
import { fileWithHash } from "./items";
import { checkPathLength, freeName, joinPath, nameKey } from "./names";
import {
  type BelowRow,
  type NodeRow,
  ancestors,
  childByKey,
  findNode,
  pathOf,
  requireFolderNode,
  requireNode,
  requireVersion,
  rootOf,
  subtree,
} from "./tree";

/** How long the trash and earlier versions are kept, and how long devices can hear of a deletion. */
export const TRASH_KEEP_MS = 30 * 24 * 60 * 60 * 1000;
export const VERSION_KEEP_MS = 30 * 24 * 60 * 60 * 1000;
export const TOMBSTONE_KEEP_MS = 90 * 24 * 60 * 60 * 1000;

/** A 409 about another file: the one that has the name, or the one as it is now. */
export class FileConflict extends HttpError {
  constructor(
    message: string,
    public node: NodeRow,
  ) {
    super(409, message);
  }
}

const reload = (tx: Pick<Db, "select">, id: string) => tx.select().from(kbNodes).where(eq(kbNodes.id, id)).get()!;

/** A node that can be changed: 404 unknown, 400 the root folder, 409 in the trash. */
function editable(tx: FilesTx, familyId: string, id: string): NodeRow {
  const node = requireNode(tx, familyId, id);
  if (node.parentId === null) throw new HttpError(400, "The top folder can't be changed");
  if (node.trashedWith) throw new HttpError(409, "This is in the trash");
  return node;
}

/** The same for a file; `nothing` is what a folder doesn't have (400). */
function editableFile(tx: FilesTx, familyId: string, id: string, nothing: "contents" | "versions"): NodeRow {
  const node = editable(tx, familyId, id);
  if (node.kind !== "file") throw new HttpError(400, `A folder has no ${nothing}`);
  return node;
}

/** 409 when `folder`, where `node` is to go, is the node itself or below it. */
function refuseIntoItself(tx: FilesTx, node: NodeRow, folder: NodeRow): void {
  if (folder.id === node.id || ancestors(tx, folder).some((a) => a.id === node.id)) throw new HttpError(409, "A folder can't be moved into itself");
}

/** The name in this folder: free (409 with what has it otherwise), or with a number. */
export function nameIn(tx: FilesTx, parentId: string, name: string, kind: "folder" | "file", opts: { rename?: boolean; self?: string } = {}): string {
  const at = (key: string) => {
    const other = childByKey(tx, parentId, key);
    return other && other.id !== opts.self ? other : null;
  };
  if (opts.rename) return freeName(name, kind, (key) => at(key) !== null);
  const other = at(nameKey(name));
  if (other) throw new FileConflict(`“${other.name}” already exists here`, other);
  return name;
}

export interface NewNode {
  kind: "folder" | "file";
  name: string;
  hash?: string;
  size?: number;
  mtime?: number;
  tags?: string[];
  importedAt?: Date | null;
}

/** Adds a node. Contents nobody sent (found again by recover.ts) have no author and no time. */
export function insertNode(tx: FilesTx, familyId: string, parentId: string, n: NewNode, userId: string | null, now: Date): NodeRow {
  const written = n.kind === "file" && userId ? { writtenById: userId, writtenAt: now } : {};
  return tx
    .insert(kbNodes)
    .values({
      id: randomUUID(),
      familyId,
      parentId,
      kind: n.kind,
      name: n.name,
      nameKey: nameKey(n.name),
      hash: n.hash ?? null,
      size: n.size ?? 0,
      mtime: n.mtime ?? now.getTime(),
      ...written,
      tags: JSON.stringify(n.tags ?? []),
      importedAt: n.importedAt ?? null,
      change: takeChanges(tx, familyId),
      createdById: userId,
      createdAt: now,
      updatedAt: now,
    })
    .returning()
    .get();
}

export function createFolder(db: Db, familyId: string, parentId: string, name: string, userId: string | null, now: Date): NodeRow {
  return db.transaction(
    (tx) => {
      const parent = requireFolderNode(tx, familyId, parentId);
      checkPathLength(joinPath(pathOf(tx, parent), name));
      return insertNode(tx, familyId, parent.id, { kind: "folder", name: nameIn(tx, parent.id, name, "folder") }, userId, now);
    },
    { behavior: "immediate" },
  );
}

/** The folder at `path` below `parent`, its missing parts made. */
function folderAt(tx: FilesTx, familyId: string, parent: NodeRow, path: string, userId: string | null, now: Date): NodeRow {
  let folder = parent;
  for (const name of path.split("/").filter(Boolean)) {
    const existing = childByKey(tx, folder.id, nameKey(name));
    if (existing && existing.kind !== "folder") throw new FileConflict(`“${existing.name}” is a file, not a folder`, existing);
    folder = existing ?? insertNode(tx, familyId, folder.id, { kind: "folder", name }, userId, now);
  }
  return folder;
}

export interface AddFile {
  parentId: string;
  name: string;
  /** A path below the parent, made as needed ("" or null: the parent itself). */
  folder?: string | null;
  mtime?: number;
  tags?: string[];
  /** A file of the family that has the contents already (outside the trash) answers instead. */
  ifNew?: boolean;
  /** A taken name gets a number (else 409). */
  rename?: boolean;
  /** inbox: *New* until an editor has looked (not a file the family already knew). folder: from the
   *  linked folder as it moves to the server; never *New*, and the folder's document at this very
   *  path becomes the file's even when the contents are others by now. (Not for the inbox: an
   *  unrelated "scan.pdf" would take over the one before.) */
  source?: "inbox" | "folder" | null;
}

/** Adds a file with the contents received in `temp` (which is used up, whatever happens). */
export async function addFile(...args: Parameters<typeof addReceived>): Promise<ReturnType<typeof addReceived>> {
  try {
    return addReceived(...args);
  } catch (err) {
    throw diskFull(err);
  } finally {
    await discardTemp(args[2]);
  }
}

/** The same without the clean-up: `temp` may be left when it throws or the file is a duplicate. */
export function addReceived(
  db: Db,
  familyId: string,
  temp: TempFile,
  input: AddFile,
  userId: string | null,
  now: Date,
): { node: NodeRow; duplicate: boolean } {
  let dropped: string[] = [];
  const added = db.transaction(
    (tx) => {
      const top = requireFolderNode(tx, familyId, input.parentId);
      const moving = input.source === "folder";
      // Where the linked folder has it: a number the name may get here isn't part of that.
      const there = joinPath(input.folder ?? "", input.name);
      const same = input.ifNew ? fileWithHash(tx, familyId, temp.hash) : null;
      if (same) {
        // Also what was there before may be damaged, or gone: from here on it isn't.
        placeBlob(familyId, temp);
        if (moving) dropped = dropLeftover(tx, familyId, temp.hash, there);
        return { node: same, duplicate: true };
      }
      const parent = folderAt(tx, familyId, top, input.folder ?? "", userId, now);
      const name = nameIn(tx, parent.id, input.name, "file", { rename: input.rename });
      const path = joinPath(pathOf(tx, parent), name);
      checkPathLength(path);
      const known = knownDocument(tx, familyId, temp.hash, moving ? there : path) ?? (moving ? documentAtPath(tx, familyId, there) : null);
      const tags = input.tags?.length ? input.tags : known ? (parseJsonArray<string>(known.tags) ?? []) : [];
      const mtime = input.mtime ?? now.getTime();
      const node = insertNode(
        tx,
        familyId,
        parent.id,
        { kind: "file", name, hash: temp.hash, size: temp.size, mtime, tags, importedAt: input.source === "inbox" && !known ? now : null },
        userId,
        now,
      );
      dropped = addEntry(tx, node, { path, hash: temp.hash, size: temp.size, mtime, tags }, known, userId, now);
      placeBlob(familyId, temp);
      return { node, duplicate: false };
    },
    { behavior: "immediate" },
  );
  deleteScanFiles(dropped);
  return added;
}

/** The contents a file has now become an earlier version, with who wrote them and when; `hash` is
 *  what it has from now on, by `userId`. */
function setContents(tx: FilesTx, node: NodeRow, next: { hash: string; size: number; mtime: number }, userId: string | null, now: Date): string[] {
  const old = { size: node.size, mtime: node.mtime, writtenById: node.writtenById, writtenAt: node.writtenAt, replacedAt: now };
  tx.insert(kbVersions)
    .values({ nodeId: node.id, familyId: node.familyId, hash: node.hash!, ...old })
    .onConflictDoUpdate({ target: [kbVersions.nodeId, kbVersions.hash], set: old })
    .run();
  tx.delete(kbVersions).where(and(eq(kbVersions.nodeId, node.id), eq(kbVersions.hash, next.hash))).run();
  tx.update(kbNodes).set({ ...next, writtenById: userId, writtenAt: now }).where(eq(kbNodes.id, node.id)).run();
  bumpNodes(tx, node.familyId, [node.id], now);
  return entryContentsChanged(tx, node.id, next, now);
}

/** New contents for a file whose current ones are `base` (409 with the file else; the very
 *  contents sent again are fine). `temp` is used up, whatever happens. */
export async function replaceContents(...args: Parameters<typeof replaceReceived>): Promise<NodeRow> {
  try {
    return replaceReceived(...args);
  } catch (err) {
    throw diskFull(err);
  } finally {
    await discardTemp(args[3]);
  }
}

/** The same without the clean-up of `temp`. */
export function replaceReceived(
  db: Db,
  familyId: string,
  id: string,
  temp: TempFile,
  input: { base: string; mtime?: number },
  userId: string | null,
  now: Date,
): NodeRow {
  let dropped: string[] = [];
  const node = db.transaction(
    (tx) => {
      const node = editableFile(tx, familyId, id, "contents");
      const mtime = input.mtime ?? now.getTime();
      if (node.hash === temp.hash) {
        placeBlob(familyId, temp);
        if (input.mtime === undefined || node.mtime === mtime) return node;
        tx.update(kbNodes).set({ mtime }).where(eq(kbNodes.id, node.id)).run();
        updateEntry(tx, node.id, { mtime }, now);
        bumpNodes(tx, familyId, [node.id], now);
        return reload(tx, node.id);
      }
      if (node.hash !== input.base) throw new FileConflict("The file changed meanwhile", node);
      dropped = setContents(tx, node, { hash: temp.hash, size: temp.size, mtime }, userId, now);
      placeBlob(familyId, temp);
      return reload(tx, node.id);
    },
    { behavior: "immediate" },
  );
  deleteScanFiles(dropped);
  return node;
}

/** Brings earlier contents back, as the newest, by `userId`; those it has now become an earlier
 *  version in turn, so a restore can itself be undone. */
export function restoreVersion(db: Db, familyId: string, id: string, hash: string, userId: string | null, now: Date): NodeRow {
  let dropped: string[] = [];
  const node = db.transaction(
    (tx) => {
      const node = editableFile(tx, familyId, id, "versions");
      if (node.hash === hash) return node;
      const version = requireVersion(tx, node.id, hash);
      if (!hasBlob(familyId, hash, version.size)) throw new HttpError(404, "The version's contents are missing on the server");
      dropped = setContents(tx, node, { hash, size: version.size, mtime: version.mtime }, userId, now);
      return reload(tx, node.id);
    },
    { behavior: "immediate" },
  );
  deleteScanFiles(dropped);
  return node;
}

/** The paths of `rows` (a subtree, its top first) when the top's is `path`. */
function pathsBelow(rows: BelowRow[], path: string): Map<string, string> {
  const paths = new Map<string, string>([[rows[0].id, path]]);
  for (const r of rows.slice(1)) paths.set(r.id, joinPath(paths.get(r.parentId!)!, r.name));
  return paths;
}

/** After a node moved or was renamed: its documents follow, it and everything below it changed. */
function moved(tx: FilesTx, familyId: string, node: NodeRow, now: Date): void {
  const rows = subtree(tx, node.id);
  const paths = pathsBelow(rows, pathOf(tx, node));
  for (const r of rows) {
    checkPathLength(paths.get(r.id)!);
    if (r.kind === "file") updateEntry(tx, r.id, { path: paths.get(r.id)! }, now);
  }
  bumpNodes(tx, familyId, rows.map((r) => r.id), now);
}

export interface NodePatch {
  name?: string;
  parentId?: string;
  tags?: string[];
  mtime?: number;
  /** An editor has looked at it (or not, after all): whether an imported file is *New*. */
  reviewed?: boolean;
}

/** The folder and name `patch` gives a node, when they are others: the folder there, the name free in it. */
function relocation(tx: FilesTx, familyId: string, node: NodeRow, patch: NodePatch): Pick<NodeRow, "parentId" | "name" | "nameKey"> | null {
  let parentId = node.parentId!;
  if (patch.parentId !== undefined) {
    const parent = requireFolderNode(tx, familyId, patch.parentId);
    refuseIntoItself(tx, node, parent);
    parentId = parent.id;
  }
  const name = patch.name ?? node.name;
  if (parentId === node.parentId && name === node.name) return null;
  nameIn(tx, parentId, name, node.kind as NewNode["kind"], { self: node.id });
  return { parentId, name, nameKey: nameKey(name) };
}

/** What else `patch` changes: tags, time, and whether it was looked at (also by being `relocated`). */
function otherChanges(node: NodeRow, patch: NodePatch, relocated: boolean, now: Date): Partial<Pick<NodeRow, "tags" | "mtime" | "reviewedAt">> {
  const set: ReturnType<typeof otherChanges> = {};
  const tags = patch.tags && JSON.stringify(patch.tags);
  if (tags !== undefined && tags !== node.tags) set.tags = tags;
  if (patch.mtime !== undefined && patch.mtime !== node.mtime) set.mtime = patch.mtime;
  const reviewed = patch.reviewed ?? (relocated ? true : undefined);
  if (node.importedAt && reviewed !== undefined && reviewed !== (node.reviewedAt !== null)) set.reviewedAt = reviewed ? now : null;
  return set;
}

/** Renames, moves, tags. A file renamed or moved counts as looked at. */
export function patchNode(db: Db, familyId: string, id: string, patch: NodePatch, now: Date): NodeRow {
  return db.transaction(
    (tx) => {
      const node = editable(tx, familyId, id);
      const relocated = relocation(tx, familyId, node, patch);
      const set = { ...relocated, ...otherChanges(node, patch, relocated !== null, now) };
      if (!Object.keys(set).length) return node;

      tx.update(kbNodes).set(set).where(eq(kbNodes.id, node.id)).run();
      if (set.tags || set.mtime !== undefined) updateEntry(tx, node.id, { tags: patch.tags, mtime: set.mtime }, now);
      if (relocated) moved(tx, familyId, reload(tx, node.id), now);
      else bumpNodes(tx, familyId, [node.id], now);
      return reload(tx, node.id);
    },
    { behavior: "immediate" },
  );
}

// ---- the trash ----

/** Where something was in the trash before it was restored, to put it back there: the folder and name
 *  it had, and whether it was there with that folder or on its own. */
export interface TrashPlace {
  parentId: string;
  name: string;
  withParent: boolean;
}

/** Puts a node in the trash, a folder with everything in it (what is there already stays there on
 *  its own). Something in the trash stays as it is. `place`: the undo of a restore. */
export function trashNode(db: Db, familyId: string, id: string, now: Date, place?: TrashPlace): NodeRow {
  return db.transaction(
    (tx) => {
      const node = requireNode(tx, familyId, id);
      if (node.parentId === null) throw new HttpError(400, "The top folder can't be changed");
      if (node.trashedWith) return node;
      const ids = subtree(tx, node.id).filter((r) => r.trashedWith === null).map((r) => r.id);
      let above: NodeRow | null = null;
      if (place) {
        above = requireNode(tx, familyId, place.parentId);
        if (above.kind !== "folder") throw new HttpError(400, "The parent isn't a folder");
        refuseIntoItself(tx, node, above);
        if (place.withParent && !above.trashedWith) throw new HttpError(409, "The folder isn't in the trash any more");
      }
      const alone = !place?.withParent;
      setTrashed(tx, ids, alone ? node.id : above!.trashedWith, now);
      if (alone) tx.update(kbNodes).set({ trashedAt: now }).where(eq(kbNodes.id, node.id)).run();
      if (!place) bumpNodes(tx, familyId, ids, now);
      else {
        // In the trash names may be taken twice.
        tx.update(kbNodes).set({ parentId: place.parentId, name: place.name, nameKey: nameKey(place.name) }).where(eq(kbNodes.id, node.id)).run();
        moved(tx, familyId, reload(tx, node.id), now);
      }
      return reload(tx, node.id);
    },
    { behavior: "immediate" },
  );
}

function setTrashed(tx: FilesTx, ids: string[], trashedWith: string | null, now: Date): void {
  for (const id of ids) {
    tx.update(kbNodes).set({ trashedWith }).where(eq(kbNodes.id, id)).run();
    updateEntry(tx, id, { trashed: trashedWith !== null }, now);
  }
}

/** Takes a node out of the trash with what went there with it: back where it was, or, when that
 *  folder is in the trash itself, into the nearest one above that isn't. A name taken meanwhile
 *  gets a number. Something outside the trash stays as it is. */
export function restoreNode(db: Db, familyId: string, id: string, now: Date): NodeRow {
  return db.transaction(
    (tx) => {
      const node = requireNode(tx, familyId, id);
      if (!node.trashedWith) return node;
      const ids = subtree(tx, node.id).filter((r) => r.trashedWith === node.trashedWith).map((r) => r.id);
      const parent = ancestors(tx, node).find((a) => a.trashedWith === null) ?? rootOf(tx, familyId);
      const name = nameIn(tx, parent.id, node.name, node.kind as NewNode["kind"], { rename: true, self: node.id });
      tx.update(kbNodes).set({ parentId: parent.id, name, nameKey: nameKey(name), trashedAt: null }).where(eq(kbNodes.id, node.id)).run();
      setTrashed(tx, ids, null, now);
      // Also what stays in the trash below it: its path may be another now.
      moved(tx, familyId, reload(tx, node.id), now);
      return reload(tx, node.id);
    },
    { behavior: "immediate" },
  );
}

/** Deletes a node in the trash for good, with what went there with it: the documents, earlier
 *  versions and contents nothing else has. A tombstone each tells the devices. What was put in the
 *  trash on its own before stays there, now below the nearest folder that isn't in it. */
export function purgeNode(db: Db, familyId: string, id: string, now: Date): void {
  const hashes: string[] = [];
  const scans: string[] = [];
  db.transaction(
    (tx) => {
      const node = findNode(tx, familyId, id);
      if (!node) throw new HttpError(404, "File not found");
      if (!node.trashedWith) throw new HttpError(409, "Only what is in the trash can be deleted for good");
      const below = subtree(tx, node.id);
      const rows = below.filter((r) => r.trashedWith === node.trashedWith);
      const gone = new Set(rows.map((r) => r.id));
      const stay = below.filter((r) => !gone.has(r.id) && gone.has(r.parentId!));
      if (stay.length) {
        const parentId = (ancestors(tx, node).find((a) => a.trashedWith === null) ?? rootOf(tx, familyId)).id;
        for (const { id } of stay) {
          tx.update(kbNodes).set({ parentId }).where(eq(kbNodes.id, id)).run();
          moved(tx, familyId, reload(tx, id), now);
        }
      }
      let change = takeChanges(tx, familyId, rows.length);
      for (const r of rows) {
        if (r.hash) hashes.push(r.hash);
        hashes.push(...tx.select({ hash: kbVersions.hash }).from(kbVersions).where(eq(kbVersions.nodeId, r.id)).all().map((v) => v.hash));
        if (r.kind === "file") {
          const docs = tx.select({ id: kbDocuments.id }).from(kbDocuments).where(eq(kbDocuments.nodeId, r.id));
          scans.push(...scanPaths(tx, inArray(kbPageScans.documentId, docs)));
        }
        tx.insert(kbNodeTombstones).values({ nodeId: r.id, familyId, change: change++, deletedAt: now }).run();
      }
      // The rest goes by the cascades.
      tx.delete(kbNodes).where(eq(kbNodes.id, node.id)).run();
    },
    { behavior: "immediate" },
  );
  deleteScanFiles(scans);
  collectBlobs(db, familyId, hashes);
}

// ---- maintenance ----

/** Deletes what has been in the trash for TRASH_KEEP_MS; how much (a folder counts once). */
export function purgeTrash(db: Db, now: Date): number {
  const before = new Date(now.getTime() - TRASH_KEEP_MS);
  const due = db.select({ id: kbNodes.id, familyId: kbNodes.familyId }).from(kbNodes).where(lt(kbNodes.trashedAt, before)).all();
  let gone = 0;
  for (const { id, familyId } of due) {
    try {
      purgeNode(db, familyId, id, now);
      gone++;
    } catch (err) {
      // Restored or deleted meanwhile, or with a folder above it.
      if (!(err instanceof HttpError)) throw err;
    }
  }
  return gone;
}

/** Deletes the contents replaced over VERSION_KEEP_MS ago. */
export function pruneVersions(db: Db, now: Date): number {
  const gone = db
    .delete(kbVersions)
    .where(lt(kbVersions.replacedAt, new Date(now.getTime() - VERSION_KEEP_MS)))
    .returning({ familyId: kbVersions.familyId, hash: kbVersions.hash })
    .all();
  for (const { familyId, hash } of gone) collectBlobs(db, familyId, [hash]);
  return gone.length;
}

/** Forgets deletions over TOMBSTONE_KEEP_MS ago: a device that last asked before them starts over. */
export function pruneTombstones(db: Db, now: Date): number {
  const old = lt(kbNodeTombstones.deletedAt, new Date(now.getTime() - TOMBSTONE_KEEP_MS));
  return db.transaction(
    (tx) => {
      const last = tx
        .select({ familyId: kbNodeTombstones.familyId, change: max(kbNodeTombstones.change) })
        .from(kbNodeTombstones)
        .where(old)
        .groupBy(kbNodeTombstones.familyId)
        .all();
      if (!last.length) return 0;
      for (const { familyId, change } of last) {
        tx.update(kbFilesState)
          .set({ prunedChange: sql`max(${kbFilesState.prunedChange}, ${change})` })
          .where(eq(kbFilesState.familyId, familyId))
          .run();
      }
      return tx.delete(kbNodeTombstones).where(old).run().changes;
    },
    { behavior: "immediate" },
  );
}
