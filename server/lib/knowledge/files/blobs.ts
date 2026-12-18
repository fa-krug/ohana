// The contents of the family's files: one blob per SHA-256 under
// MEDIA_ROOT/files/<familyId>/<first 2>/<hash>, shared by the files and earlier versions that have
// it. An upload is streamed into a temporary file on the same volume (files/<familyId>/.tmp/),
// hashed and counted on the way, and put in its place by a rename.
//
// Who may delete one, and when: the rename happens inside the immediate transaction that writes
// the row needing it (`placeBlob`), and a deletion inside one that has just found no row needing
// it (`collectBlobs`). SQLite lets one such transaction run at a time, across the server and the
// worker, so a blob can't go between an upload finding it there and its row being written.
//
// The app puts a file's original in the trash once the server says it has the contents. So what it
// says is true: a blob counts only with its whole size on the disk (`hasBlob`), contents that come
// again always take the place of those there (`placeBlob`: the ones just hashed are right, the old ones
// may be damaged or gone), and file and folders are written through before the row is.

import { createHash, randomUUID } from "node:crypto";
import { closeSync, existsSync, fsyncSync, mkdirSync, openSync, readdirSync, renameSync, rmSync, statSync, unlinkSync } from "node:fs";
import { type FileHandle, mkdir, open, rm } from "node:fs/promises";
import { dirname, join } from "node:path";
import { and, eq, isNotNull } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { deletedFamilies, families, kbFilesState, kbNodes, kbVersions } from "@/lib/db/schema";
import { HttpError } from "@/lib/api/http";
import { resolveMediaPath } from "@/lib/meals/images/storage";

/** The folder under MEDIA_ROOT that holds the families' files. */
export const FILES_DIR = "files";
/** The largest file (the app leaves out files over 100 000 000 bytes). */
export const MAX_FILE_BYTES = 100 * 1024 * 1024;
/** A temporary file not written to for this long was left by a server that died. */
export const TEMP_KEEP_MS = 60 * 60 * 1000;
/** Contents no row knows are kept this long. They are the family's originals: a database brought back
 *  from yesterday's copy doesn't know today's uploads, and that mustn't delete them. */
export const ORPHAN_KEEP_MS = 30 * 24 * 60 * 60 * 1000;
const TEMP_DIR = ".tmp";
const HASH_RE = /^[0-9a-f]{64}$/;
const FAMILY_RE = /^[A-Za-z0-9-]{10,64}$/;

/** A family's folder of blobs. */
function familyDir(familyId: string): string {
  const dir = FAMILY_RE.test(familyId) ? resolveMediaPath(`${FILES_DIR}/${familyId}`) : null;
  if (!dir) throw new Error(`Not a family's id: ${familyId}`);
  return dir;
}

export function blobPath(familyId: string, hash: string): string {
  if (!HASH_RE.test(hash)) throw new Error(`Not a hash: ${hash}`);
  return join(familyDir(familyId), hash.slice(0, 2), hash);
}

/** Whether contents are on the disk, whole as far as their size says. */
export function hasBlob(familyId: string, hash: string, size: number): boolean {
  return statSync(blobPath(familyId, hash), { throwIfNoEntry: false })?.size === size;
}

/** Has a folder's entries on the disk, so that a file renamed into it is still there after a power cut.
 *  Some file systems (network shares) can't and say so: they get what they can do. */
export function syncFolder(path: string): void {
  const fd = openSync(path, "r");
  try {
    fsyncSync(fd);
  } catch (err) {
    if (!["EINVAL", "EPERM", "EACCES", "EISDIR", "ENOTSUP"].includes((err as NodeJS.ErrnoException).code ?? "")) throw err;
  } finally {
    closeSync(fd);
  }
}

/** Families whose folder (and the ones above it) this process has seen onto the disk. */
const settled = new Set<string>();

/** Contents received, waiting in a temporary file. */
export interface TempFile {
  path: string;
  hash: string;
  size: number;
}

export async function discardTemp(temp: Pick<TempFile, "path">): Promise<void> {
  await rm(temp.path, { force: true }).catch((e) => console.warn(`[files] could not delete ${temp.path}:`, e));
}

const tooLarge = (max: number) => new HttpError(413, `The file is too large (max. ${Math.floor(max / 1024 / 1024)} MB)`);

/** A full disk (or quota, or database file) as what the client should hear: 507; anything else as it is. */
export function diskFull(err: unknown): unknown {
  const code = (err as { code?: unknown } | null)?.code;
  if (code !== "ENOSPC" && code !== "EDQUOT" && code !== "SQLITE_FULL") return err;
  console.error("[files] the disk is full:", err);
  return new HttpError(507, "The server's disk is full: the file couldn't be stored");
}

/**
 * Writes `source` into a temporary file, at most `maxBytes` (413 as soon as there is more), and
 * onto the disk for good (the app puts the original in the trash once the server has it). A
 * failure, also the client going away or a full disk (507), leaves no file behind.
 */
export async function receive(
  familyId: string,
  source: AsyncIterable<Uint8Array> | Iterable<Uint8Array>,
  maxBytes = MAX_FILE_BYTES,
): Promise<TempFile> {
  return receiveInto(join(familyDir(familyId), TEMP_DIR), source, maxBytes);
}

/** The same into a folder of the caller's (hidden there until it is renamed). */
export async function receiveInto(dir: string, source: AsyncIterable<Uint8Array> | Iterable<Uint8Array>, maxBytes = MAX_FILE_BYTES): Promise<TempFile> {
  const path = join(dir, `.${randomUUID()}.part`);
  const sha = createHash("sha256");
  let size = 0;
  let file: FileHandle | null = null;
  try {
    await mkdir(dir, { recursive: true });
    file = await open(path, "wx");
    for await (const chunk of source) {
      size += chunk.byteLength;
      if (size > maxBytes) throw tooLarge(maxBytes);
      sha.update(chunk);
      await file.writeFile(chunk);
    }
    await file.sync();
    await file.close();
    file = null;
    return { path, hash: sha.digest("hex"), size };
  } catch (err) {
    await file?.close().catch(() => {});
    await discardTemp({ path });
    throw diskFull(err);
  }
}

/** The request's body as a temporary file; 422 when it isn't what `hash` says. */
export async function receiveBody(familyId: string, req: Request, hash: string | null, maxBytes = MAX_FILE_BYTES): Promise<TempFile> {
  const length = Number(req.headers.get("content-length") ?? 0);
  if (length > maxBytes) throw tooLarge(maxBytes);
  let temp: TempFile;
  try {
    temp = await receive(familyId, (req.body ?? []) as AsyncIterable<Uint8Array>, maxBytes);
  } catch (err) {
    if (req.signal.aborted) throw new HttpError(400, "The upload was cancelled");
    throw err;
  }
  if (hash !== null && temp.hash !== hash) {
    await discardTemp(temp);
    throw new HttpError(422, "The bytes don't have this hash");
  }
  return temp;
}

/** Puts received contents in their place, for good; call it in the immediate transaction that writes
 *  (or has found) the row needing them. They take the place of those there, if any. */
export function placeBlob(familyId: string, temp: TempFile): void {
  const path = blobPath(familyId, temp.hash);
  const folder = dirname(path);
  const family = dirname(folder);
  const made = mkdirSync(folder, { recursive: true });
  renameSync(temp.path, path);
  syncFolder(folder);
  if (made) syncFolder(family);
  if (!settled.has(family)) {
    syncFolder(dirname(family));
    syncFolder(dirname(dirname(family)));
    settled.add(family);
  }
}

/** The contents all families' files and earlier versions have, by their path below MEDIA_ROOT, with
 *  their size. Throws when the database can't say: nobody may take that for "none". */
export function neededContents(db: Pick<Db, "select">): Map<string, number> {
  const out = new Map<string, number>();
  const add = (rows: { familyId: string; hash: string | null; size: number }[]) => {
    for (const { familyId, hash, size } of rows) if (hash) out.set(`${FILES_DIR}/${familyId}/${hash.slice(0, 2)}/${hash}`, size);
  };
  add(db.select({ familyId: kbVersions.familyId, hash: kbVersions.hash, size: kbVersions.size }).from(kbVersions).all());
  add(db.select({ familyId: kbNodes.familyId, hash: kbNodes.hash, size: kbNodes.size }).from(kbNodes).where(isNotNull(kbNodes.hash)).all());
  return out;
}

/** Whether a file or an earlier version of the family has these contents. */
export function isNeeded(tx: Pick<Db, "select">, familyId: string, hash: string): boolean {
  return (
    !!tx.select({ id: kbNodes.id }).from(kbNodes).where(and(eq(kbNodes.familyId, familyId), eq(kbNodes.hash, hash))).limit(1).get() ||
    !!tx.select({ id: kbVersions.nodeId }).from(kbVersions).where(and(eq(kbVersions.familyId, familyId), eq(kbVersions.hash, hash))).limit(1).get()
  );
}

/** Deletes those of the blobs nothing needs any more; how many went. Never throws. */
export function collectBlobs(db: Db, familyId: string, hashes: Iterable<string>): number {
  let gone = 0;
  for (const hash of new Set(hashes)) {
    try {
      const path = blobPath(familyId, hash);
      if (isNeeded(db, familyId, hash) || !existsSync(path)) continue;
      db.transaction(
        (tx) => {
          if (isNeeded(tx, familyId, hash)) return;
          unlinkSync(path);
          gone++;
        },
        { behavior: "immediate" },
      );
    } catch (e) {
      console.warn(`[files] could not delete the contents ${hash} of family ${familyId}:`, e);
    }
  }
  return gone;
}

/** Deletes every file of a family (once the family is deleted). */
export function deleteFamilyFiles(familyId: string): void {
  if (!FAMILY_RE.test(familyId)) return; // never had any
  try {
    rmSync(familyDir(familyId), { recursive: true, force: true });
  } catch (e) {
    console.warn(`[files] could not delete the files of family ${familyId}:`, e);
  }
}

const entries = (dir: string) => {
  try {
    return readdirSync(dir, { withFileTypes: true });
  } catch {
    return [];
  }
};

/** Unknown families' folders this process has told of. */
const told = new Set<string>();

/** Maintenance: deletes temporary files left behind and, after ORPHAN_KEEP_MS, blobs nothing needs
 *  (an upload whose transaction failed after its rename). Folders of families this database doesn't
 *  know are left alone (and told of once): it may be a new one beside another's media folder. */
export function sweepFiles(db: Db, now: Date): { temps: number; blobs: number } {
  const root = resolveMediaPath(FILES_DIR);
  let temps = 0;
  let blobs = 0;
  if (!root) return { temps, blobs };
  const olderThan = (path: string, ms: number) => {
    try {
      return statSync(path).mtimeMs < now.getTime() - ms;
    } catch {
      return false; // gone meanwhile
    }
  };
  for (const family of entries(root)) {
    if (!family.isDirectory() || !FAMILY_RE.test(family.name)) continue;
    if (!db.select({ id: kbFilesState.familyId }).from(kbFilesState).where(eq(kbFilesState.familyId, family.name)).get()) {
      tellUnknown(db, root, family.name);
      continue;
    }
    const dir = join(root, family.name);
    for (const part of entries(dir)) {
      if (!part.isDirectory()) continue;
      const files = entries(join(dir, part.name)).filter((f) => f.isFile());
      if (part.name !== TEMP_DIR) {
        const old = files.filter((f) => HASH_RE.test(f.name) && olderThan(join(dir, part.name, f.name), ORPHAN_KEEP_MS));
        blobs += collectBlobs(db, family.name, old.map((f) => f.name));
        continue;
      }
      for (const f of files) {
        const path = join(dir, part.name, f.name);
        if (!olderThan(path, TEMP_KEEP_MS)) continue;
        rmSync(path, { force: true });
        temps++;
      }
    }
  }
  return { temps, blobs };
}

/** Says once that a folder holds files of a family this database doesn't know (nor has deleted). */
function tellUnknown(db: Db, root: string, familyId: string): void {
  if (told.has(familyId)) return;
  const known =
    db.select({ id: families.id }).from(families).where(eq(families.id, familyId)).get() ??
    db.select({ id: deletedFamilies.familyId }).from(deletedFamilies).where(eq(deletedFamilies.familyId, familyId)).get();
  const dir = join(root, familyId);
  if (known || !entries(dir).some((part) => part.name !== TEMP_DIR && entries(join(dir, part.name)).length)) return;
  told.add(familyId);
  console.warn(`[files] ${dir} belongs to no family of this database; it is left alone`);
}
