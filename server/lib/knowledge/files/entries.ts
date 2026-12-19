// The index entries of the family's files: each file has one document (`kb_documents.node_id`)
// that search, cards and sources work with. Its path, name, tags, size, time and hash follow the
// file; its text comes from a device (PUT /knowledge/files/items/{id}/text), and until then it is
// *unread* (`reader` 0). All of it inside the transactions of store.ts.

import { randomUUID } from "node:crypto";
import { and, count, desc, eq, inArray, isNotNull, isNull, lt, ne, or, gt, sql, type SQL } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { kbDocuments, kbNodes, kbPageScans } from "@/lib/db/schema";
import { HttpError } from "@/lib/api/http";
import {
  type DocumentRow,
  type DocumentStatus,
  type UploadInput,
  UNREAD,
  freshText,
  parseJsonArray,
  replaceText,
  restoredColumns,
  storeText,
} from "../documents";
import { ensureFolder, getFolder } from "../folders";
import { nameOf } from "../input";
import { deleteScanFiles, scanPaths } from "../scan-files";
import { scansEnabled } from "../scans";
import type { FilesTx } from "./changes";
import { type NodeRow, requireNode } from "./tree";

/** Files whose text comes from the app's OCR reader (PDFs and images): the newer reader reads
 *  them better, and their pages can be pictures for the family's AI. Others are read as ever. */
export const OCR_NAME = /\.(pdf|jpe?g|png|heic|heif|tiff?)$/i;

/** A file's entry; null for a folder. */
export function entryOf(tx: Pick<Db, "select">, nodeId: string): DocumentRow | null {
  return tx.select().from(kbDocuments).where(eq(kbDocuments.nodeId, nodeId)).get() ?? null;
}

interface FileFacts {
  path: string;
  hash: string;
  size: number;
  mtime: number;
  tags: string[];
}

/** No text yet: a device has to read the file. */
function unread(file: FileFacts): UploadInput {
  return { ...file, pages: [], reader: UNREAD };
}

/** The document of a linked folder a new file is (the iCloud folder moving to the server): the
 *  one with its contents, at its path if there are several, else one whose file was still there
 *  last. It keeps its id, text, card, person and whether it is left out. */
export function knownDocument(tx: Pick<Db, "select">, familyId: string, hash: string, path: string): DocumentRow | null {
  return (
    tx
      .select()
      .from(kbDocuments)
      .where(and(eq(kbDocuments.familyId, familyId), isNull(kbDocuments.nodeId), eq(kbDocuments.hash, hash)))
      .orderBy(desc(sql`${kbDocuments.path} = ${path}`), sql`${kbDocuments.status} = 'missing'`, kbDocuments.createdAt, kbDocuments.id)
      .limit(1)
      .get() ?? null
  );
}

/** The linked folder's document at exactly this path, whatever its contents: while the folder moves
 *  to the server (`source=folder`), its file there changed since a device last read it. */
export function documentAtPath(tx: Pick<Db, "select">, familyId: string, path: string): DocumentRow | null {
  return (
    tx
      .select()
      .from(kbDocuments)
      .where(and(eq(kbDocuments.familyId, familyId), isNull(kbDocuments.nodeId), eq(kbDocuments.path, path)))
      .get() ?? null
  );
}

/** Makes `known` the new file's entry, else a new one. With other contents than the file it keeps
 *  its id, whose it is and whether it is left out; its text, card and page scans go, a device has
 *  to read the file. Returns the scans' files to delete after the transaction. */
export function addEntry(
  tx: FilesTx,
  node: Pick<NodeRow, "id" | "familyId">,
  file: FileFacts,
  known: DocumentRow | null,
  userId: string | null,
  now: Date,
): string[] {
  if (known) {
    tx.update(kbDocuments)
      .set({
        nodeId: node.id,
        path: file.path,
        name: nameOf(file.path),
        tags: JSON.stringify(file.tags),
        size: file.size,
        mtime: file.mtime,
        ...(known.status === "missing" ? restoredColumns(known) : { missingSince: null }),
        updatedAt: now,
      })
      .where(eq(kbDocuments.id, known.id))
      .run();
    if (known.hash === file.hash) return [];
    const { dropped } = replaceText(tx, known, unread(file), now);
    tx.update(kbDocuments)
      .set({ personUserId: known.personUserId, personPersonId: known.personPersonId })
      .where(eq(kbDocuments.id, known.id))
      .run();
    return dropped;
  }
  const { folder } = ensureFolder(tx, node.familyId, userId, now);
  tx.insert(kbDocuments)
    .values({
      id: randomUUID(),
      familyId: node.familyId,
      folderId: folder.id,
      nodeId: node.id,
      path: file.path,
      name: nameOf(file.path),
      ...freshText(unread(file)),
      status: "pending",
      createdAt: now,
      updatedAt: now,
    })
    .run();
  return [];
}

/** Deletes the documents `where` picks, of linked folders only (never one with a file on the
 *  server); how many, and their page scans' files to delete after the transaction. */
function dropDocuments(tx: FilesTx, where: SQL | undefined): { removed: number; dropped: string[] } {
  const gone = and(isNull(kbDocuments.nodeId), where);
  const dropped = scanPaths(tx, inArray(kbPageScans.documentId, tx.select({ id: kbDocuments.id }).from(kbDocuments).where(gone)));
  return { removed: tx.delete(kbDocuments).where(gone).run().changes, dropped };
}

/** The linked folder's document of a file the server has already under another name (the folder held
 *  it twice): gone, so that it isn't found beside the one with the file. Only at this very path
 *  and with these very contents. */
export function dropLeftover(tx: FilesTx, familyId: string, hash: string, path: string): string[] {
  return dropDocuments(tx, and(eq(kbDocuments.familyId, familyId), eq(kbDocuments.path, path), eq(kbDocuments.hash, hash))).dropped;
}

/** The linked folder has moved to the server (POST …/folder-moved): its documents whose file was
 *  gone from it before (`missing`, or `missingSince`) go. The others without a file stay (`left`):
 *  their files weren't moved, so they may still be in the folder. */
export function folderMoved(db: Db, folder: { id: string; familyId: string }): { removed: number; left: number } {
  const { removed, dropped, left } = db.transaction(
    (tx) => {
      const own = and(eq(kbDocuments.familyId, folder.familyId), eq(kbDocuments.folderId, folder.id));
      const gone = dropDocuments(tx, and(own, or(eq(kbDocuments.status, "missing"), isNotNull(kbDocuments.missingSince))));
      const left = tx.select({ n: count() }).from(kbDocuments).where(and(own, isNull(kbDocuments.nodeId))).get()?.n ?? 0;
      return { ...gone, left };
    },
    { behavior: "immediate" },
  );
  deleteScanFiles(dropped);
  return { removed, left };
}

/** The file has other contents: its text, card and page scans go, a device has to read it again.
 *  Returns the scans' files to delete after the transaction. */
export function entryContentsChanged(tx: FilesTx, nodeId: string, file: Omit<FileFacts, "path" | "tags">, now: Date): string[] {
  const doc = entryOf(tx, nodeId);
  if (!doc) return [];
  return replaceText(tx, doc, unread({ ...file, path: doc.path, tags: parseJsonArray<string>(doc.tags) ?? [] }), now).dropped;
}

/** Changes an entry's columns that follow the file. */
export function updateEntry(tx: FilesTx, nodeId: string, set: { path?: string; tags?: string[]; mtime?: number; trashed?: boolean }, now: Date): void {
  tx.update(kbDocuments)
    .set({
      ...(set.path !== undefined ? { path: set.path, name: nameOf(set.path) } : {}),
      ...(set.tags ? { tags: JSON.stringify(set.tags) } : {}),
      ...(set.mtime !== undefined ? { mtime: set.mtime } : {}),
      ...(set.trashed !== undefined ? { trashed: set.trashed } : {}),
      updatedAt: now,
    })
    .where(eq(kbDocuments.nodeId, nodeId))
    .run();
}

/** A device's text of a file (PUT …/items/{id}/text): as an upload of a linked folder's document
 *  (`storeText`: idempotent, a newer reader, `reread`, `scansChecked`). 409 when the file has
 *  other contents by now or is in the trash. */
export function storeFileText(
  db: Db,
  familyId: string,
  nodeId: string,
  input: { hash: string; reader: number; pages: string[]; reread: boolean; scansChecked: boolean; byName?: boolean },
  now: Date,
): { id: string; status: DocumentStatus } {
  let dropped: string[] = [];
  const result = db.transaction(
    (tx) => {
      const node = requireNode(tx, familyId, nodeId);
      const doc = entryOf(tx, node.id);
      if (!doc) throw new HttpError(400, "A folder has no text");
      if (node.trashedWith) throw new HttpError(409, "The file is in the trash");
      if (node.hash !== input.hash) throw new HttpError(409, "The file changed");
      const stored = storeText(
        tx,
        doc,
        { path: doc.path, size: doc.size, mtime: doc.mtime, tags: parseJsonArray<string>(doc.tags) ?? [], ...input },
        now,
      );
      dropped = stored.dropped;
      return { id: doc.id, status: stored.status };
    },
    { behavior: "immediate" },
  );
  deleteScanFiles(dropped);
  return result;
}

/** Which documents a device should read the file of, for `reader`, the version of its OCR reader:
 *  those no device has read, PDFs and images an older one read, while the assistant reads the
 *  knowledge base those whose pages it hasn't seen (`scansChecked`), and those whose text is only
 *  their name (`byName`) in a format the device reads (`reads`, extensions). Never left out ones. */
function wantsReading(db: Db, familyId: string, reader: number, reads: string[]): SQL {
  const ocr = sql`(${sql.join(["pdf", "jpg", "jpeg", "png", "heic", "heif", "tif", "tiff"].map((e) => sql`${kbDocuments.name} like ${`%.${e}`}`), sql` or `)})`;
  const judge = reader >= 2 && !!getFolder(db, familyId)?.aiScans && scansEnabled(db, familyId);
  return and(
    eq(kbDocuments.familyId, familyId),
    isNotNull(kbDocuments.nodeId),
    eq(kbDocuments.trashed, false),
    ne(kbDocuments.status, "excluded"),
    or(
      eq(kbDocuments.reader, UNREAD),
      and(ocr, or(lt(kbDocuments.reader, reader), judge ? eq(kbDocuments.scansChecked, false) : undefined)),
      reads.length > 0
        ? and(eq(kbDocuments.byName, true), or(...reads.map((e) => sql`lower(${kbDocuments.name}) like ${`%.${e}`}`)))
        : undefined,
    ),
  )!;
}

/** The files a device should read (GET …/unread), oldest first, after the file `after`. */
export function unreadFiles(
  db: Db,
  familyId: string,
  opts: { reader: number; reads?: string[]; limit: number; after: { createdAt: number; id: string } | null },
): NodeRow[] {
  const { after } = opts;
  return db
    .select({ node: kbNodes })
    .from(kbDocuments)
    .innerJoin(kbNodes, eq(kbNodes.id, kbDocuments.nodeId))
    .where(
      and(
        wantsReading(db, familyId, opts.reader, opts.reads ?? []),
        after
          ? or(
              gt(kbNodes.createdAt, new Date(after.createdAt)),
              and(eq(kbNodes.createdAt, new Date(after.createdAt)), gt(kbNodes.id, after.id)),
            )
          : undefined,
      ),
    )
    .orderBy(kbNodes.createdAt, kbNodes.id)
    .limit(opts.limit)
    .all()
    .map((r) => r.node);
}

/** The entries of nodes: document id and whether it is left out, by node id. */
export function entriesOf(db: Pick<Db, "select">, nodeIds: string[]): Map<string, { documentId: string; excluded: boolean }> {
  const out = new Map<string, { documentId: string; excluded: boolean }>();
  for (let i = 0; i < nodeIds.length; i += 500) {
    for (const d of db
      .select({ nodeId: kbDocuments.nodeId, id: kbDocuments.id, status: kbDocuments.status })
      .from(kbDocuments)
      .where(inArray(kbDocuments.nodeId, nodeIds.slice(i, i + 500)))
      .all()) {
      out.set(d.nodeId!, { documentId: d.id, excluded: d.status === "excluded" });
    }
  }
  return out;
}
