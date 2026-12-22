// Where things are in the bucket, below the settings' prefix:
//
//   not encrypted     media/<path below MEDIA_ROOT>          e.g. media/recipes/12_1700000000000.webp
//                     db/ohana-YYYY-MM-DD.db, db/ohana-YYYY-MM-DDTHHMM.db (copies.ts)
//   encrypted         encrypted-<key id>/media/<HMAC of "media/<path>">
//                     encrypted-<key id>/db/ohana-YYYY-MM-DD.db
//
// With encryption the real name is inside the object (crypto.ts). Every key has a folder of its own,
// so turning encryption on or changing the key starts a new backup instead of mixing two. The database
// copies keep their day: the restore picks one by it, and it tells nothing.

import { createHash } from "node:crypto";
import type { S3Client } from "./client";
import type { BackupS3Config } from "./config";
import { type DatabaseCopy, databaseCopy } from "./copies";
import { encrypt, encryptedSize, keyId, nameHider } from "./crypto";

/** Folders of MEDIA_ROOT that only hold pictures on their way to the AI, or smaller copies of the
 *  photos (made again when asked for). */
export const TEMPORARY_FOLDERS = new Set(["knowledge", "assistant", "variants"]);
/** A document's contents, named by their SHA-256: files/<family>/<its first 2>/<hash>. */
const BLOB = /^files\/[^/]+\/([0-9a-f]{2})\/(\1[0-9a-f]{62})$/;

/** The SHA-256 a path says its file has (a document's contents), or null. */
export const blobHash = (path: string): string | null => BLOB.exec(path)?.[2] ?? null;

/** Whether a path below MEDIA_ROOT is backed up: not what is hidden, unfinished or temporary, and
 *  under files/ only finished documents. Also what a restore may write: a plain relative path. */
export function isBackedUp(path: string): boolean {
  const parts = path.split("/");
  if (TEMPORARY_FOLDERS.has(parts[0])) return false;
  if (parts.some((p) => !p || p.startsWith(".")) || /[\\\0]|\.tmp$/.test(path)) return false;
  return parts[0] !== "files" || blobHash(path) !== null;
}

/** The bucket's layout for these settings. */
export class BackupObjects {
  private readonly root: string;
  private readonly hide: ((name: string) => string) | null;

  constructor(private readonly config: BackupS3Config) {
    const key = config.encryptionKey;
    this.root = key ? `encrypted-${keyId(key)}/` : "";
    this.hide = key ? nameHider(key) : null;
  }

  get mediaPrefix(): string {
    return `${this.root}media/`;
  }

  get databasePrefix(): string {
    return `${this.root}db/`;
  }

  /** The object of a thing by its name, "media/<path>" or "db/<copy>". */
  key(name: string): string {
    if (this.hide && name.startsWith("media/")) return `${this.mediaPrefix}${this.hide(name)}`;
    return `${this.root}${name}`;
  }

  /** How long the object of a file of `size` bytes is. */
  size(name: string, size: number): number {
    return this.config.encryptionKey ? encryptedSize(name, size) : size;
  }

  async put(client: S3Client, name: string, source: AsyncIterable<Uint8Array>, size: number): Promise<void> {
    const key = this.config.encryptionKey;
    await client.put(this.key(name), key ? encrypt(key, name, source) : source, this.size(name, size));
  }

  /** The database copies in the bucket, oldest first. */
  async databases(client: S3Client): Promise<DatabaseCopy[]> {
    const copies: DatabaseCopy[] = [];
    for await (const { key, modified } of client.list(this.databasePrefix)) {
      const copy = databaseCopy(key.slice(this.databasePrefix.length), modified);
      if (copy) copies.push(copy);
    }
    return copies.sort((a, b) => a.at - b.at || Number(a.nightly) - Number(b.nightly));
  }
}

/** Passes a stream on and throws at its end when its SHA-256 isn't `hash`. */
export async function* checked(source: AsyncIterable<Uint8Array>, hash: string): AsyncGenerator<Uint8Array> {
  const sum = createHash("sha256");
  for await (const chunk of source) {
    sum.update(chunk);
    yield chunk;
  }
  if (sum.digest("hex") !== hash) throw new WrongHashError();
}

export class WrongHashError extends Error {
  constructor() {
    super("The contents don't have their SHA-256: the file is damaged");
    this.name = "WrongHashError";
  }
}
