// Brings a backup in S3-compatible storage back into an empty data folder: the database copy of a
// day (the newest by default) and every file of MEDIA_ROOT. It needs nothing but the settings
// (scripts/restore-s3.ts: flags, BACKUP_S3_* or questions, with the encryption key): what an object is, the bucket says (objects.ts).
//
// The database gets its name last, so a restore that broke off (no connection) left none and can
// simply be started again; files already there and whole aren't fetched twice. Every document's
// SHA-256 is checked, and whether all contents the database refers to are there. Contents it doesn't
// know (added after the copy) become files in a folder "Recovered" (lib/knowledge/files/recover.ts).

import { createHash } from "node:crypto";
import { createReadStream, existsSync } from "node:fs";
import { mkdir, open, rename, rm, stat } from "node:fs/promises";
import { basename, dirname, join } from "node:path";
import Database from "better-sqlite3";
import { drizzle } from "drizzle-orm/better-sqlite3";
import { migrate } from "drizzle-orm/better-sqlite3/migrator";
import * as schema from "@/lib/db/schema";
import { renewFilesEpochs } from "@/lib/knowledge/files/changes";
import { recoverContents } from "@/lib/knowledge/files/recover";
import { S3Client, S3Error, type S3Object } from "./client";
import type { BackupS3Config } from "./config";
import { decrypt, DecryptError } from "./crypto";
import { BackupObjects, blobHash, checked, isBackedUp, WrongHashError } from "./objects";

/** Files fetched at once. */
const AT_ONCE = 4;
/** Tries of a download that breaks off (each request has its own retries). */
const ATTEMPTS = 3;

export interface RestoreOptions {
  config: BackupS3Config;
  client: S3Client;
  databaseFile: string;
  mediaRoot: string;
  /** "YYYY-MM-DD": that night's copy (without one, the day's last); "YYYY-MM-DDTHHMM": one between the
   *  nights. Default: the newest of all. */
  date?: string;
  log?: (msg: string) => void;
}

export interface RestoreResult {
  /** The database copy's name. */
  database: string;
  files: number;
  bytes: number;
  documents: number;
  /** Objects that couldn't be used, with the reason. */
  damaged: string[];
  /** Documents the database refers to whose contents aren't there: files/<family>/<2>/<hash>. */
  missing: string[];
  /** Files added after the copy was made: now in "Recovered", by number. */
  recovered: number;
  /** Contents of families the copy doesn't know; on the disk, but nobody's. */
  unknown: string[];
}

/** Why a restore can't start; nothing was changed. */
export class RestoreError extends Error {}

export async function restoreBackup(opts: RestoreOptions): Promise<RestoreResult> {
  const { client, config, databaseFile, mediaRoot } = opts;
  const log = opts.log ?? (() => {});
  for (const file of [databaseFile, `${databaseFile}-wal`, `${databaseFile}-journal`]) {
    if (existsSync(file)) throw new RestoreError(`There is a database already: ${file}. Restore only into an empty data folder (move it away first)`);
  }
  const objects = new BackupObjects(config);
  const name = await pickCopy(opts, objects);
  log(`database copy ${name}`);

  const unfinished = join(dirname(databaseFile), `.${basename(databaseFile)}.restore.tmp`);
  try {
    await fetchCopy(opts, objects, name, unfinished);
    const referred = checkDatabase(unfinished);
    const result = await fetchMedia(opts, objects, log);
    const missing = [];
    for (const path of referred) if (!existsSync(join(mediaRoot, path))) missing.push(path);
    const extra = recover(unfinished, mediaRoot);
    await rename(unfinished, databaseFile);
    return { database: name, ...result, documents: referred.length, missing, ...extra };
  } finally {
    for (const end of ["", "-wal", "-shm", "-journal"]) await rm(`${unfinished}${end}`, { force: true });
  }
}

async function pickCopy({ client, config, date }: RestoreOptions, objects: BackupObjects): Promise<string> {
  const copies = await objects.databases(client);
  if (!copies.length) {
    let other = false;
    for await (const { key } of client.list("")) {
      if (/(^|\/)db\/ohana-/.test(key)) {
        other = true;
        break;
      }
    }
    if (!other) throw new RestoreError("The bucket holds no backup here: check BACKUP_S3_BUCKET and BACKUP_S3_PREFIX");
    throw new RestoreError(
      config.encryptionKey
        ? "The backup in the bucket wasn't made with this BACKUP_S3_ENCRYPTION_KEY (or isn't encrypted)"
        : "The backup in the bucket is encrypted: set the BACKUP_S3_ENCRYPTION_KEY it was made with",
    );
  }
  if (date === undefined) return copies[copies.length - 1].name;
  const wanted = copies.find((c) => c.label === date) ?? copies.findLast((c) => c.label.startsWith(`${date}T`));
  if (!wanted) throw new RestoreError(`There is no copy of ${date}. There are: ${copies.map((c) => c.label).join(", ")}`);
  return wanted.name;
}

/** Makes files of the contents the copy doesn't know. It may be from before an update: then it gets
 *  the migrations the server would apply at its start. */
function recover(file: string, mediaRoot: string): { recovered: number; unknown: string[] } {
  const sqlite = new Database(file);
  try {
    sqlite.pragma("foreign_keys = ON");
    const db = drizzle(sqlite, { schema });
    migrate(db, { migrationsFolder: "./drizzle" });
    return recoverContents(db, mediaRoot, new Date());
  } finally {
    sqlite.close();
  }
}

/** Writes a stream to `file` by way of a temporary one beside it: there whole, or not at all. */
async function write(file: string, body: AsyncIterable<Uint8Array>): Promise<number> {
  await mkdir(dirname(file), { recursive: true });
  const temporary = join(dirname(file), `.${basename(file)}.tmp`);
  let size = 0;
  try {
    const out = await open(temporary, "w");
    try {
      for await (const chunk of body) {
        await out.writeFile(chunk);
        size += chunk.length;
      }
      await out.sync();
    } finally {
      await out.close();
    }
    await rename(temporary, file);
  } catch (err) {
    await rm(temporary, { force: true });
    throw err;
  }
  return size;
}

/** Runs `get` again when the download broke off. */
async function again<T>(get: () => Promise<T>): Promise<T> {
  for (let attempt = 1; ; attempt++) {
    try {
      return await get();
    } catch (err) {
      if (!(err instanceof S3Error) || err.status !== 0 || attempt >= ATTEMPTS) throw err;
    }
  }
}

async function fetchCopy({ client, config }: RestoreOptions, objects: BackupObjects, name: string, to: string): Promise<void> {
  await again(async () => {
    const object = await client.get(objects.key(`db/${name}`));
    if (!object) throw new RestoreError(`${name} isn't in the bucket any more`);
    let body = object.body;
    if (config.encryptionKey) {
      const opened = await decrypt(config.encryptionKey, object.body);
      if (opened.name !== `db/${name}`) throw new DecryptError(`${name} holds something else: ${opened.name}`);
      body = opened.body;
    }
    await write(to, body);
  });
}

/** Checks the copy and lists the paths of the contents its documents and their versions have. The
 *  devices read their files anew from it: they have seen later changes than this copy knows. */
function checkDatabase(file: string): string[] {
  const damaged = () => new RestoreError("The database copy is damaged: try an earlier one with --date");
  const sqlite = new Database(file);
  try {
    try {
      if (sqlite.pragma("quick_check", { simple: true }) !== "ok") throw damaged();
    } catch (err) {
      throw err instanceof RestoreError ? err : damaged();
    }
    sqlite.pragma("journal_mode = DELETE"); // nothing left beside the file when it is renamed
    // Copies from before phase 14 don't have these tables.
    const has = (table: string) =>
      sqlite.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?").get(table) !== undefined;
    if (has("kb_files_state")) renewFilesEpochs(drizzle(sqlite, { schema }));
    const paths = new Set<string>();
    for (const table of ["kb_nodes", "kb_versions"].filter(has)) {
      const rows = sqlite.prepare(`SELECT DISTINCT family_id AS family, hash FROM ${table} WHERE hash IS NOT NULL`).all() as { family: string; hash: string }[];
      for (const { family, hash } of rows) paths.add(`files/${family}/${hash.slice(0, 2)}/${hash}`);
    }
    return [...paths];
  } finally {
    sqlite.close();
  }
}

async function fetchMedia(opts: RestoreOptions, objects: BackupObjects, log: (msg: string) => void) {
  const result = { files: 0, bytes: 0, damaged: [] as string[] };
  const waiting: S3Object[] = [];
  for await (const object of opts.client.list(objects.mediaPrefix)) waiting.push(object);
  log(`${waiting.length} files in the bucket`);
  let next = 0;
  let failed = false;
  const work = async () => {
    while (next < waiting.length && !failed) {
      const object = waiting[next++];
      try {
        const size = await again(() => fetchFile(opts, objects, object));
        result.bytes += size;
        result.files++;
        if (result.files % 500 === 0) log(`${result.files} of ${waiting.length} files`);
      } catch (err) {
        if (!(err instanceof DecryptError || err instanceof WrongHashError)) {
          failed = true; // the others end after the file they're at
          throw err;
        }
        log(`damaged: ${object.key}: ${err.message}`);
        result.damaged.push(`${object.key}: ${err.message}`);
      }
    }
  };
  const ended = await Promise.allSettled(Array.from({ length: AT_ONCE }, work));
  for (const worker of ended) if (worker.status === "rejected") throw worker.reason;
  return result;
}

/** Fetches one file to its place; its size. */
async function fetchFile({ client, config, mediaRoot }: RestoreOptions, objects: BackupObjects, object: S3Object): Promise<number> {
  // Only what a backup writes: never a path that leads out of the folder.
  const safe = (path: string) => {
    if (!isBackedUp(path)) throw new DecryptError(`Not a file of a backup: ${path}`);
    return path;
  };
  let path = object.key.slice(objects.mediaPrefix.length);
  if (!config.encryptionKey) safe(path);
  const got = await client.get(object.key);
  if (!got) throw new DecryptError("It isn't in the bucket any more");
  try {
    let body = got.body;
    if (config.encryptionKey) {
      const opened = await decrypt(config.encryptionKey, got.body);
      // The object's name is made from the one inside: otherwise somebody put another one there.
      if (objects.key(opened.name) !== object.key) throw new DecryptError(`It holds something else: ${opened.name}`);
      path = safe(opened.name.slice("media/".length));
      body = opened.body;
    }
    const file = join(mediaRoot, path);
    const hash = blobHash(path);
    const there = await stat(file).catch(() => null);
    if (there?.isFile() && objects.size(`media/${path}`, there.size) === object.size && (!hash || await hasHash(file, hash))) {
      return there.size;
    }
    return await write(file, hash ? checked(body, hash) : body);
  } finally {
    got.cancel();
  }
}

async function hasHash(file: string, hash: string): Promise<boolean> {
  const sum = createHash("sha256");
  for await (const chunk of createReadStream(file)) sum.update(chunk as Buffer);
  return sum.digest("hex") === hash;
}
