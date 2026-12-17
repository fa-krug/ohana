// Documents whose contents aren't on the server's disk although the database has them: a damaged card,
// a folder deleted by hand, a disk that isn't mounted. The bucket then may hold the last copy: it is
// never deleted there (backup.ts), and fetched back from here, checked against its SHA-256.

import { lstat, readdir, stat } from "node:fs/promises";
import { join } from "node:path";
import type { Db } from "@/lib/db";
import { backupObjects } from "@/lib/db/schema";
import { FILES_DIR, discardTemp, isNeeded, placeBlob, receive } from "@/lib/knowledge/files/blobs";
import { type S3Client, S3Error } from "./client";
import type { BackupS3Config } from "./config";
import { decrypt, DecryptError } from "./crypto";
import { isMarkedMediaRoot } from "./media";
import { type BackupObjects, blobHash, WrongHashError } from "./objects";

/** A document that couldn't be fetched is asked for again after this long. */
const RETRY_MS = 60 * 60_000;

/** Whether the database has a file or an earlier version with the contents at this path. */
export function isReferred(db: Pick<Db, "select">, path: string): boolean {
  const hash = blobHash(path);
  return hash !== null && isNeeded(db, path.split("/")[1], hash);
}

/** Those of `needed` (path → size) that aren't on the disk. `here`: what the listing found; only with
 *  `all` those are looked at too, for one that was cut off. */
export async function lackingContents(root: string, needed: Map<string, number>, here: ReadonlyMap<string, unknown>, all: boolean): Promise<string[]> {
  const lacking: string[] = [];
  for (const [path, size] of needed) {
    if (!all && here.has(path)) continue;
    // Asked again: it may have come after the listing.
    const found = await stat(join(root, path)).catch((err: NodeJS.ErrnoException) => {
      if (err.code === "ENOENT") return null;
      throw err;
    });
    if (found?.size !== size) lacking.push(path);
  }
  return lacking;
}

/** Whether the documents' folder looks like the mount point of a disk that isn't there: an empty
 *  folder (or a link that leads nowhere) that never held any. Deleted altogether it doesn't. */
export async function looksUnmounted(root: string): Promise<boolean> {
  const folder = join(root, FILES_DIR);
  if (!(await lstat(folder).catch(() => null))) return false;
  const names = await readdir(folder).catch(() => [] as string[]);
  return !names.some((n) => !n.startsWith(".")) && !(await isMarkedMediaRoot(folder));
}

export interface FetchOptions {
  db: Db;
  client: S3Client;
  config: BackupS3Config;
  objects: BackupObjects;
  now: () => Date;
  log: (msg: string) => void;
  /** When a document was asked for in vain, kept between the runs. */
  tried: Map<string, number>;
}

/** Fetches the documents back; those that are still missing. Throws when the storage can't be reached
 *  or the disk is full. */
export async function fetchBack(opts: FetchOptions, lacking: string[]): Promise<string[]> {
  const { tried, log, now } = opts;
  for (const path of tried.keys()) if (!lacking.includes(path)) tried.delete(path);
  const missing: string[] = [];
  for (const path of lacking) {
    const last = tried.get(path);
    if (last !== undefined && now().getTime() - last < RETRY_MS) {
      missing.push(path);
      continue;
    }
    try {
      await fetchOne(opts, path);
      tried.delete(path);
      log(`${path} was missing here: fetched back from the bucket`);
    } catch (err) {
      const bad = err instanceof DecryptError || err instanceof WrongHashError || (err instanceof S3Error && err.status !== 0);
      if (!bad || !(err instanceof Error)) throw err;
      tried.set(path, now().getTime());
      missing.push(path);
      log(`${path} is missing here and couldn't be fetched back: ${err.message}`);
    }
  }
  return missing;
}

async function fetchOne({ db, client, config, objects, now }: FetchOptions, path: string): Promise<void> {
  const name = `media/${path}`;
  const familyId = path.split("/")[1];
  const got = await client.get(objects.key(name));
  if (!got) throw new DecryptError("it isn't in the bucket either");
  let temp;
  try {
    let body = got.body;
    if (config.encryptionKey) {
      const opened = await decrypt(config.encryptionKey, got.body);
      if (opened.name !== name) throw new DecryptError("the bucket holds something else there");
      body = opened.body;
    }
    temp = await receive(familyId, body);
  } finally {
    got.cancel();
  }
  try {
    const { hash, size } = temp;
    if (hash !== blobHash(path)) throw new WrongHashError();
    const received = temp;
    db.transaction(
      (tx) => {
        if (!isNeeded(tx, familyId, hash)) return; // deleted meanwhile
        placeBlob(familyId, received);
        const values = { size, mtime: now().getTime(), goneSince: null };
        tx.insert(backupObjects).values({ path, uploadedAt: now(), ...values })
          .onConflictDoUpdate({ target: backupObjects.path, set: values }).run();
      },
      { behavior: "immediate" },
    );
  } finally {
    await discardTemp(temp);
  }
}

