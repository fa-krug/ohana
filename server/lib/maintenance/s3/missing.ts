// Documents and photos that aren't on the server's disk although the database has them: a damaged card,
// a folder deleted by hand, a disk that isn't mounted. The bucket then may hold the last copy: it is
// never deleted there (backup.ts), and fetched back from here: a document checked against its SHA-256,
// a photo (recipes', members', families') against the size it had when it was sent.

import { renameSync, statSync } from "node:fs";
import { lstat, readdir, stat } from "node:fs/promises";
import { dirname, join } from "node:path";
import { eq, isNotNull } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { backupObjects, families, familyMembers, familyPeople, recipes } from "@/lib/db/schema";
import { FILES_DIR, discardTemp, isNeeded, neededContents, placeBlob, receive, receiveInto, syncFolder } from "@/lib/knowledge/files/blobs";
import { type S3Client, S3Error } from "./client";
import type { BackupS3Config } from "./config";
import { decrypt, DecryptError } from "./crypto";
import { isMarkedMediaRoot } from "./media";
import { type BackupObjects, blobHash, isBackedUp, WrongHashError } from "./objects";

/** A document that couldn't be fetched is asked for again after this long. */
const RETRY_MS = 60 * 60_000;

/** Where the database keeps a photo's path below MEDIA_ROOT. */
const PHOTOS = [
  [recipes, recipes.image],
  [familyMembers, familyMembers.photo],
  [familyMembers, familyMembers.photoOriginal],
  [familyPeople, familyPeople.photo],
  [familyPeople, familyPeople.photoOriginal],
  [families, families.photo],
  [families, families.photoOriginal],
] as const;

/** The paths of all photos the database refers to. */
export function photoPaths(db: Pick<Db, "select">): Set<string> {
  const out = new Set<string>();
  for (const [table, column] of PHOTOS) {
    for (const { path } of db.select({ path: column }).from(table).where(isNotNull(column)).all()) if (path) out.add(path);
  }
  return out;
}

/** Everything under MEDIA_ROOT the database refers to, with its size (null for a photo: the database
 *  doesn't know). Throws when it can't say. */
export function neededFiles(db: Pick<Db, "select">): Map<string, number | null> {
  const out = new Map<string, number | null>(neededContents(db));
  for (const path of photoPaths(db)) if (isBackedUp(path)) out.set(path, null);
  return out;
}

/** Whether the database refers to the file at this path: a document's contents or a photo. */
export function isReferred(db: Pick<Db, "select">, path: string): boolean {
  const hash = blobHash(path);
  if (hash !== null) return isNeeded(db, path.split("/")[1], hash);
  return PHOTOS.some(([table, column]) => !!db.select({ path: column }).from(table).where(eq(column, path)).limit(1).get());
}

/** Those of `needed` (path → size) that aren't on the disk. `here`: what the listing found; only with
 *  `all` those are looked at too, for a document that was cut off. */
export async function lackingContents(root: string, needed: Map<string, number | null>, here: ReadonlyMap<string, unknown>, all: boolean): Promise<string[]> {
  const lacking: string[] = [];
  for (const [path, size] of needed) {
    if (!all && here.has(path)) continue;
    // Asked again: it may have come after the listing.
    const found = await stat(join(root, path)).catch((err: NodeJS.ErrnoException) => {
      if (err.code === "ENOENT") return null;
      throw err;
    });
    if (!found || (size !== null && found.size !== size)) lacking.push(path);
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
  mediaRoot: string;
  now: () => Date;
  log: (msg: string) => void;
  /** When a document was asked for in vain, kept between the runs. */
  tried: Map<string, number>;
  /** Photos that never were in the bucket: told once in the log, no problem of the backup's. */
  unheard: Set<string>;
}

/** Nobody's fault but not to be had: a photo that was gone before there was a backup. */
class NeverBackedUp extends Error {}

/** Fetches the documents and photos back; those that are still missing. Throws when the storage can't be reached
 *  or the disk is full. */
export async function fetchBack(opts: FetchOptions, lacking: string[]): Promise<{ missing: string[]; back: number }> {
  let back = 0;
  const { tried, unheard, log, now } = opts;
  for (const path of tried.keys()) if (!lacking.includes(path)) tried.delete(path);
  const missing: string[] = [];
  for (const path of lacking) {
    const last = tried.get(path);
    if (last !== undefined && now().getTime() - last < RETRY_MS) {
      if (!unheard.has(path)) missing.push(path);
      continue;
    }
    try {
      await fetchOne(opts, path);
      tried.delete(path);
      back++;
      log(`${path} was missing here: fetched back from the bucket`);
      unheard.delete(path);
    } catch (err) {
      if (err instanceof NeverBackedUp) {
        tried.set(path, now().getTime());
        if (!unheard.has(path)) log(`${path} is neither here nor in the bucket, and never was backed up`);
        unheard.add(path);
        continue;
      }
      const bad = err instanceof DecryptError || err instanceof WrongHashError || (err instanceof S3Error && err.status !== 0);
      if (!bad || !(err instanceof Error)) throw err;
      tried.set(path, now().getTime());
      missing.push(path);
      log(`${path} is missing here and couldn't be fetched back: ${err.message}`);
    }
  }
  return { missing, back };
}

async function fetchOne({ db, client, config, objects, mediaRoot, now }: FetchOptions, path: string): Promise<void> {
  const name = `media/${path}`;
  const wanted = blobHash(path);
  const familyId = path.split("/")[1];
  const target = join(mediaRoot, path);
  const sent = db.select().from(backupObjects).where(eq(backupObjects.path, path)).get();
  const got = await client.get(objects.key(name));
  if (!got) throw wanted || sent ? new DecryptError("it isn't in the bucket either") : new NeverBackedUp();
  let temp;
  try {
    if (!wanted && sent && got.size !== objects.size(name, sent.size)) throw new DecryptError("the bucket's copy is cut off");
    let body = got.body;
    if (config.encryptionKey) {
      const opened = await decrypt(config.encryptionKey, got.body);
      if (opened.name !== name) throw new DecryptError("the bucket holds something else there");
      body = opened.body;
    }
    temp = wanted ? await receive(familyId, body) : await receiveInto(dirname(target), body);
  } finally {
    got.cancel();
  }
  try {
    const { hash, size } = temp;
    if (wanted && hash !== wanted) throw new WrongHashError();
    const received = temp;
    db.transaction(
      (tx) => {
        if (!isReferred(tx, path)) return; // deleted meanwhile
        if (wanted) placeBlob(familyId, received);
        else {
          renameSync(received.path, target);
          syncFolder(dirname(target));
        }
        const values = { size, mtime: Math.floor(statSync(target).mtimeMs), goneSince: null };
        tx.insert(backupObjects).values({ path, uploadedAt: now(), ...values })
          .onConflictDoUpdate({ target: backupObjects.path, set: values }).run();
      },
      { behavior: "immediate" },
    );
  } finally {
    await discardTemp(temp);
  }
}

