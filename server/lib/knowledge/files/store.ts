// Changing the family's files (editors): every function is one immediate transaction that checks
// what it needs, writes, and gives each node it changed the next number of the family's counter
// (changes.ts), so `/changes` tells every device. The documents (entries.ts) follow in the same
// transaction. Given a transaction (the assistant's several changes at once), it runs inside it.
// Every file is directly in the family's root node: there are no folders (tags sort the files).

import { randomUUID } from "node:crypto";
import { and, eq, inArray, lt, max, sql } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { kbDocuments, kbFilesState, kbNodes, kbNodeTombstones, kbPageScans, kbVersions } from "@/lib/db/schema";
import { HttpError } from "@/lib/api/http";
import { MAX_DOCUMENT_PEOPLE, documentPeopleIds, parseJsonArray, setDocumentPeople } from "../documents";
import { deleteScanFiles, scanPaths } from "../scan-files";
import { collectBlobs, discardTemp, diskFull, hasBlob, placeBlob, type TempFile } from "./blobs";
import { bumpNodes, takeChanges, type FilesTx } from "./changes";
import { addEntry, documentAtPath, dropLeftover, entryContentsChanged, entryOf, knownDocument, updateEntry } from "./entries";
import { fileWithHash } from "./items";
import { checkPathLength, freeName, joinPath, nameKey, withFolderTags } from "./names";
import { type NodeRow, childByKey, findNode, pathOf, requireNode, requireRootId, requireVersion, rootOf } from "./tree";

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

/** A file that can be changed: 404 unknown, 400 the root, 409 in the trash. */
function editable(tx: FilesTx, familyId: string, id: string, inTrash = false): NodeRow {
  const node = requireNode(tx, familyId, id);
  if (node.parentId === null) throw new HttpError(400, "The top can't be changed");
  if (node.trashedWith && !inTrash) throw new HttpError(409, "This is in the trash");
  return node;
}

/** The name among the root's files (`rootId`): free (409 with what has it otherwise), or with a number. */
export function nameIn(tx: FilesTx, rootId: string, name: string, opts: { rename?: boolean; self?: string } = {}): string {
  const at = (key: string) => {
    const other = childByKey(tx, rootId, key);
    return other && other.id !== opts.self ? other : null;
  };
  if (opts.rename) return freeName(name, (key) => at(key) !== null);
  const other = at(nameKey(name));
  if (other) throw new FileConflict(`“${other.name}” already exists here`, other);
  return name;
}

export interface NewNode {
  name: string;
  hash: string;
  size: number;
  mtime: number;
  tags?: string[];
  importedAt?: Date | null;
}

/** Adds a file to the root (`rootId`). Contents nobody sent (found again by recover.ts) have no
 *  author and no time. */
export function insertNode(tx: FilesTx, familyId: string, rootId: string, n: NewNode, userId: string | null, now: Date): NodeRow {
  const written = userId ? { writtenById: userId, writtenAt: now } : {};
  return tx
    .insert(kbNodes)
    .values({
      id: randomUUID(),
      familyId,
      parentId: rootId,
      kind: "file",
      name: n.name,
      nameKey: nameKey(n.name),
      hash: n.hash,
      size: n.size,
      mtime: n.mtime,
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

export interface AddFile {
  name: string;
  /** The folders the file was in ("Archiv/2024"; an older app's inbox, the linked folder moving
   *  here): they become tags after `tags` (withFolderTags). With `source` folder also where the
   *  linked folder has it. The file itself always goes to the root. */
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
  /** Members (ids) Finder's list named (upload `finderTags`): they become the file's people, after
   *  those its document has already (one taken over from the linked folder), as an editor sets them.
   *  None: the people are left alone (the card may still guess). */
  people?: string[];
  /** An editor chose `people` (upload `peopleEdited`): the file's people are exactly those, also none,
   *  and the card no longer guesses. */
  peopleEdited?: boolean;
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
      const root = rootOf(tx, familyId);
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
      const name = nameIn(tx, root.id, input.name, { rename: input.rename });
      const path = name;
      const known = knownDocument(tx, familyId, temp.hash, moving ? there : path) ?? (moving ? documentAtPath(tx, familyId, there) : null);
      const given = input.tags?.length ? input.tags : known ? (parseJsonArray<string>(known.tags) ?? []) : [];
      const tags = withFolderTags(given, (input.folder ?? "").split("/").filter(Boolean));
      const mtime = input.mtime ?? now.getTime();
      const node = insertNode(
        tx,
        familyId,
        root.id,
        { name, hash: temp.hash, size: temp.size, mtime, tags, importedAt: input.source === "inbox" && !known ? now : null },
        userId,
        now,
      );
      dropped = addEntry(tx, node, { path, hash: temp.hash, size: temp.size, mtime, tags }, known, userId, now);
      if (input.peopleEdited) {
        const entry = entryOf(tx, node.id);
        if (entry) setDocumentPeople(tx as unknown as Db, familyId, entry.id, input.people ?? [], now);
      } else if (input.people?.length) addPeople(tx as unknown as Db, familyId, node.id, input.people, now);
      placeBlob(familyId, temp);
      return { node: reload(tx, node.id), duplicate: false };
    },
    { behavior: "immediate" },
  );
  deleteScanFiles(dropped);
  return added;
}

/** Adds `people` (member ids) after the file's document's people, as an editor sets them. */
function addPeople(tx: Db, familyId: string, nodeId: string, people: string[], now: Date) {
  const entry = entryOf(tx, nodeId);
  if (!entry) return;
  const before = documentPeopleIds(tx, [entry.id]).get(entry.id) ?? [];
  const after = [...new Set([...before, ...people])].slice(0, MAX_DOCUMENT_PEOPLE);
  if (after.join() !== before.join()) setDocumentPeople(tx, familyId, entry.id, after, now);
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
      const node = editable(tx, familyId, id);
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
      const node = editable(tx, familyId, id);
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

/** After a file was renamed (or went back to the root): its document follows, the file changed. */
function renamed(tx: FilesTx, familyId: string, node: NodeRow, now: Date): void {
  const path = pathOf(node);
  checkPathLength(path);
  updateEntry(tx, node.id, { path }, now);
  bumpNodes(tx, familyId, [node.id], now);
}

export interface NodePatch {
  name?: string;
  /** Only the root (a no-op): files aren't in folders. Older apps still send it. */
  parentId?: string;
  tags?: string[];
  mtime?: number;
  /** An editor has looked at it (or not, after all): whether an imported file is *New*. */
  reviewed?: boolean;
}

/** The name `patch` gives a file, when it is another: free among the root's files (409 else). */
function renaming(tx: FilesTx, familyId: string, node: NodeRow, patch: NodePatch): Pick<NodeRow, "name" | "nameKey"> | null {
  if (patch.parentId !== undefined) requireRootId(tx, familyId, patch.parentId);
  const name = patch.name ?? node.name;
  if (name === node.name) return null;
  nameIn(tx, node.parentId!, name, { self: node.id });
  return { name, nameKey: nameKey(name) };
}

/** What else `patch` changes: tags, time, and whether it was looked at (also by being `renamed`). */
function otherChanges(node: NodeRow, patch: NodePatch, renamed: boolean, now: Date): Partial<Pick<NodeRow, "tags" | "mtime" | "reviewedAt">> {
  const set: ReturnType<typeof otherChanges> = {};
  const tags = patch.tags && JSON.stringify(patch.tags);
  if (tags !== undefined && tags !== node.tags) set.tags = tags;
  if (patch.mtime !== undefined && patch.mtime !== node.mtime) set.mtime = patch.mtime;
  const reviewed = patch.reviewed ?? (renamed ? true : undefined);
  if (node.importedAt && reviewed !== undefined && reviewed !== (node.reviewedAt !== null)) set.reviewedAt = reviewed ? now : null;
  return set;
}

/** Renames, tags. A file renamed counts as looked at. A file in the trash takes only its tags
 *  (the family's tags are renamed there too, and that is undone this way). */
export function patchNode(db: Db, familyId: string, id: string, patch: NodePatch, now: Date): NodeRow {
  const onlyTags = patch.tags !== undefined && Object.entries(patch).every(([key, value]) => key === "tags" || value === undefined);
  return db.transaction(
    (tx) => {
      const node = editable(tx, familyId, id, onlyTags);
      const name = renaming(tx, familyId, node, patch);
      const set = { ...name, ...otherChanges(node, patch, name !== null, now) };
      if (!Object.keys(set).length) return node;

      tx.update(kbNodes).set(set).where(eq(kbNodes.id, node.id)).run();
      if (set.tags || set.mtime !== undefined) updateEntry(tx, node.id, { tags: patch.tags, mtime: set.mtime }, now);
      if (name) renamed(tx, familyId, reload(tx, node.id), now);
      else bumpNodes(tx, familyId, [node.id], now);
      return reload(tx, node.id);
    },
    { behavior: "immediate" },
  );
}

// ---- the family's tags ----

/** A tag renamed (`to`) or removed (null) on every file of the family carrying exactly `from`, in
 *  the trash too, in one transaction: each changed file's document follows and the file is
 *  changed for the devices. Renamed in place; a file that has `to` already (case ignored) just
 *  loses `from`. The files changed, each with its tags before. */
export function retagNodes(db: Db, familyId: string, from: string, to: string | null, now: Date): { id: string; tags: string[] }[] {
  return db.transaction(
    (tx) => {
      const rows = tx
        .select({ id: kbNodes.id, tags: kbNodes.tags })
        .from(kbNodes)
        .where(and(eq(kbNodes.familyId, familyId), sql`exists (select 1 from json_each(${kbNodes.tags}) where json_each.value = ${from})`))
        .orderBy(kbNodes.id)
        .all();
      const changed: { id: string; tags: string[] }[] = [];
      for (const row of rows) {
        const tags = parseJsonArray<string>(row.tags) ?? [];
        const next = swapTag(tags, from, to);
        if (JSON.stringify(next) === JSON.stringify(tags)) continue;
        tx.update(kbNodes).set({ tags: JSON.stringify(next) }).where(eq(kbNodes.id, row.id)).run();
        updateEntry(tx, row.id, { tags: next }, now);
        changed.push({ id: row.id, tags });
      }
      bumpNodes(tx, familyId, changed.map((c) => c.id), now);
      return changed;
    },
    { behavior: "immediate" },
  );
}

/** `tags` with `from` replaced by `to` where it was (dropped when `to` is null or among the others,
 *  case ignored). */
export function swapTag(tags: string[], from: string, to: string | null): string[] {
  const merge = to === null || tags.some((t) => t !== from && t.toLowerCase() === to.toLowerCase());
  return tags.flatMap((t) => (t !== from ? [t] : merge ? [] : [to!]));
}

// ---- the trash ----

/** What a file was called in the trash before it was restored, to put it back there as it was (the
 *  undo of a restore). `parentId` is the root's (older apps' bodies say so); `withParent` is
 *  always false: there are no folders to be in the trash with. */
export interface TrashPlace {
  parentId: string;
  name: string;
  withParent: false;
}

/** Puts a file in the trash; one there already stays as it is. `place`: the undo of a restore. */
export function trashNode(db: Db, familyId: string, id: string, now: Date, place?: TrashPlace): NodeRow {
  return db.transaction(
    (tx) => {
      const node = requireNode(tx, familyId, id);
      if (node.parentId === null) throw new HttpError(400, "The top can't be changed");
      if (node.trashedWith) return node;
      if (place) requireRootId(tx, familyId, place.parentId);
      tx.update(kbNodes).set({ trashedWith: node.id, trashedAt: now }).where(eq(kbNodes.id, node.id)).run();
      updateEntry(tx, node.id, { trashed: true }, now);
      // In the trash names may be taken twice.
      if (place && place.name !== node.name) {
        tx.update(kbNodes).set({ name: place.name, nameKey: nameKey(place.name) }).where(eq(kbNodes.id, node.id)).run();
        renamed(tx, familyId, reload(tx, node.id), now);
      } else bumpNodes(tx, familyId, [node.id], now);
      return reload(tx, node.id);
    },
    { behavior: "immediate" },
  );
}

/** Takes a file out of the trash, back among the others; a name taken meanwhile gets a number.
 *  One outside the trash stays as it is. */
export function restoreNode(db: Db, familyId: string, id: string, now: Date): NodeRow {
  return db.transaction(
    (tx) => {
      const node = requireNode(tx, familyId, id);
      if (!node.trashedWith) return node;
      const root = rootOf(tx, familyId);
      const name = nameIn(tx, root.id, node.name, { rename: true, self: node.id });
      tx.update(kbNodes)
        .set({ parentId: root.id, name, nameKey: nameKey(name), trashedWith: null, trashedAt: null })
        .where(eq(kbNodes.id, node.id))
        .run();
      updateEntry(tx, node.id, { trashed: false }, now);
      renamed(tx, familyId, reload(tx, node.id), now);
      return reload(tx, node.id);
    },
    { behavior: "immediate" },
  );
}

/** Deletes a file in the trash for good: its document, earlier versions and contents nothing else
 *  has. A tombstone tells the devices. */
export function purgeNode(db: Db, familyId: string, id: string, now: Date): void {
  const hashes: string[] = [];
  let scans: string[] = [];
  db.transaction(
    (tx) => {
      const node = findNode(tx, familyId, id);
      if (!node) throw new HttpError(404, "File not found");
      if (!node.trashedWith) throw new HttpError(409, "Only what is in the trash can be deleted for good");
      if (node.hash) hashes.push(node.hash);
      hashes.push(...tx.select({ hash: kbVersions.hash }).from(kbVersions).where(eq(kbVersions.nodeId, node.id)).all().map((v) => v.hash));
      scans = scanPaths(tx, inArray(kbPageScans.documentId, tx.select({ id: kbDocuments.id }).from(kbDocuments).where(eq(kbDocuments.nodeId, node.id))));
      tx.insert(kbNodeTombstones).values({ nodeId: node.id, familyId, change: takeChanges(tx, familyId), deletedAt: now }).run();
      // The document and the versions go by the cascades.
      tx.delete(kbNodes).where(eq(kbNodes.id, node.id)).run();
    },
    { behavior: "immediate" },
  );
  deleteScanFiles(scans);
  collectBlobs(db, familyId, hashes);
}

// ---- maintenance ----

/** Deletes what has been in the trash for TRASH_KEEP_MS; how many files. */
export function purgeTrash(db: Db, now: Date): number {
  const before = new Date(now.getTime() - TRASH_KEEP_MS);
  const due = db.select({ id: kbNodes.id, familyId: kbNodes.familyId }).from(kbNodes).where(lt(kbNodes.trashedAt, before)).all();
  let gone = 0;
  for (const { id, familyId } of due) {
    try {
      purgeNode(db, familyId, id, now);
      gone++;
    } catch (err) {
      // Restored or deleted meanwhile.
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
