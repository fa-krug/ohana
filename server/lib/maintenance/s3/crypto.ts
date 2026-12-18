// Encryption of what goes to the bucket (BACKUP_S3_ENCRYPTION_KEY): AES-256-GCM over a stream, so a
// file of any size never has to be in memory, and nothing is used that wasn't authenticated.
//
//   object  = header, chunk 0, chunk 1, …, last chunk
//   header  = "OHANABK" | 0x01 (the version) | salt (32 random bytes)             40 bytes
//   chunk   = AES-256-GCM(up to 65536 bytes) | tag (16 bytes); all but the last are full
//   key     = HKDF-SHA256(master key, salt, "ohana-backup object")                  per object
//   nonce   = chunk number (11 bytes, big endian) | 1 for the last chunk, else 0
//   AAD     = the header
//   content = length of the name (2 bytes, big endian) | the name (UTF-8) | the file's bytes
//
// The key is fresh for every object, so a counter is a safe nonce; with the number and the "last"
// mark in it, chunks that are swapped, left out, cut off at the end or added after it don't decrypt.
// The name inside says what the object is ("media/files/<family>/<2>/<hash>", "db/ohana-….db"):
// the restore needs no database, and an object can't pass for another one.

import { createCipheriv, createDecipheriv, createHmac, hkdfSync, randomBytes } from "node:crypto";

const MAGIC = Buffer.from("OHANABK\x01", "latin1");
const SALT_BYTES = 32;
export const HEADER_BYTES = MAGIC.length + SALT_BYTES;
export const CHUNK_BYTES = 64 * 1024;
const TAG_BYTES = 16;

/** The object can't be read: another key, or its bytes were changed or cut off. */
export class DecryptError extends Error {
  constructor(message = "Can't be decrypted: another BACKUP_S3_ENCRYPTION_KEY, or the object is damaged") {
    super(message);
    this.name = "DecryptError";
  }
}

const objectKey = (master: Buffer, salt: Buffer) =>
  Buffer.from(hkdfSync("sha256", master, salt, "ohana-backup object", 32));

function nonce(index: number, last: boolean): Buffer {
  const n = Buffer.alloc(12);
  n.writeUIntBE(index, 5, 6);
  n[11] = last ? 1 : 0;
  return n;
}

/** How many bytes `encrypt` makes of a file of `size` bytes. */
export function encryptedSize(name: string, size: number): number {
  const plain = 2 + Buffer.byteLength(name) + size;
  return HEADER_BYTES + plain + TAG_BYTES * Math.ceil(plain / CHUNK_BYTES);
}

/** Cuts a stream into pieces of `size` bytes, each with whether it is the last (which is never
 *  empty unless the stream is). */
async function* pieces(source: AsyncIterable<Uint8Array>, size: number): AsyncGenerator<{ piece: Buffer; last: boolean }> {
  let rest: Buffer = Buffer.alloc(0);
  for await (const chunk of source) {
    rest = rest.length ? Buffer.concat([rest, chunk]) : Buffer.from(chunk.buffer, chunk.byteOffset, chunk.length);
    let at = 0;
    // A full piece waits until more follows: only then it surely isn't the last.
    for (; rest.length - at > size; at += size) yield { piece: rest.subarray(at, at + size), last: false };
    // A copy: the source may reuse its buffer.
    rest = Buffer.from(rest.subarray(at));
  }
  yield { piece: rest, last: true };
}

async function* withName(name: string, source: AsyncIterable<Uint8Array>): AsyncGenerator<Uint8Array> {
  const bytes = Buffer.from(name, "utf8");
  if (bytes.length > 0xffff) throw new Error("The name is too long");
  const length = Buffer.alloc(2);
  length.writeUInt16BE(bytes.length);
  yield Buffer.concat([length, bytes]);
  yield* source;
}

export async function* encrypt(
  master: Buffer,
  name: string,
  source: AsyncIterable<Uint8Array>,
): AsyncGenerator<Buffer> {
  const salt = randomBytes(SALT_BYTES);
  const header = Buffer.concat([MAGIC, salt]);
  const key = objectKey(master, salt);
  yield header;
  let index = 0;
  for await (const { piece, last } of pieces(withName(name, source), CHUNK_BYTES)) {
    const cipher = createCipheriv("aes-256-gcm", key, nonce(index++, last)).setAAD(header);
    yield Buffer.concat([cipher.update(piece), cipher.final(), cipher.getAuthTag()]);
  }
}

/** Opens an object: its name at once, the file's bytes as a stream that throws a DecryptError where
 *  the object isn't what `encrypt` made. Whoever writes the bytes somewhere keeps them only once the
 *  stream has ended: only then they're known to be complete. */
export async function decrypt(
  master: Buffer,
  source: AsyncIterable<Uint8Array>,
): Promise<{ name: string; body: AsyncGenerator<Buffer> }> {
  const plain = decryptChunks(master, source);
  // The name is at most 64 KiB and so may reach into the second chunk.
  let start: Buffer = Buffer.alloc(0);
  const need = () => (start.length < 2 ? 2 : 2 + start.readUInt16BE(0));
  while (start.length < need()) {
    const next = await plain.next();
    if (next.done) throw new DecryptError();
    start = Buffer.concat([start, next.value]);
  }
  const end = need();
  async function* body(): AsyncGenerator<Buffer> {
    if (start.length > end) yield start.subarray(end);
    yield* plain;
  }
  return { name: start.toString("utf8", 2, end), body: body() };
}

async function* decryptChunks(master: Buffer, source: AsyncIterable<Uint8Array>): AsyncGenerator<Buffer> {
  const iterator = source[Symbol.asyncIterator]();
  try {
    let head: Buffer = Buffer.alloc(0);
    while (head.length < HEADER_BYTES) {
      const next = await iterator.next();
      if (next.done) throw new DecryptError();
      head = Buffer.concat([head, next.value]);
    }
    const header = Buffer.from(head.subarray(0, HEADER_BYTES));
    if (!header.subarray(0, MAGIC.length).equals(MAGIC)) {
      throw new DecryptError("Not encrypted by this version of Ohana");
    }
    const key = objectKey(master, header.subarray(MAGIC.length));
    async function* rest(): AsyncGenerator<Uint8Array> {
      yield head.subarray(HEADER_BYTES);
      for (let next = await iterator.next(); !next.done; next = await iterator.next()) yield next.value;
    }
    let index = 0;
    for await (const { piece, last } of pieces(rest(), CHUNK_BYTES + TAG_BYTES)) {
      if (piece.length < TAG_BYTES) throw new DecryptError();
      const at = piece.length - TAG_BYTES;
      const decipher = createDecipheriv("aes-256-gcm", key, nonce(index++, last))
        .setAAD(header)
        .setAuthTag(piece.subarray(at));
      let plain: Buffer;
      try {
        plain = Buffer.concat([decipher.update(piece.subarray(0, at)), decipher.final()]);
      } catch {
        throw new DecryptError();
      }
      yield plain;
    }
  } finally {
    await iterator.return?.();
  }
}

/** Makes the names the objects of an encrypted backup have in the bucket: nothing about the families
 *  or their documents (a document's hash would tell whoever has the same file that it is there). The
 *  same name every time, so a file is uploaded once; made with a key of its own. */
export function nameHider(master: Buffer): (name: string) => string {
  const key = Buffer.from(hkdfSync("sha256", master, "", "ohana-backup names", 32));
  return (name) => createHmac("sha256", key).update(name).digest("hex");
}

/** Which key a folder of the bucket was written with (says nothing about the key itself). */
export function keyId(master: Buffer): string {
  return Buffer.from(hkdfSync("sha256", master, "", "ohana-backup key id", 8)).toString("hex");
}
