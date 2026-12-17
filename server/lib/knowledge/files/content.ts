// Serving a file's bytes (GET …/items/{id}/content): streamed, in parts when asked (`Range`), never
// shown by a browser as a page of this site: always a download, never sniffed.

import { open } from "node:fs/promises";
import { Readable } from "node:stream";
import { CORS, HttpError } from "@/lib/api/http";
import { blobPath } from "./blobs";

/** The part a `Range` header asks for: [first, last]; null for the whole file (no header, one this
 *  doesn't read, several parts); "none" when there is no such part. */
export function parseRange(header: string | null, size: number): [number, number] | "none" | null {
  const m = header && /^bytes=\s*(\d*)\s*-\s*(\d*)\s*$/i.exec(header);
  if (!m || (!m[1] && !m[2])) return null;
  if (!m[1]) {
    // The last bytes of it.
    const count = Number(m[2]);
    return count === 0 || size === 0 ? "none" : [Math.max(0, size - count), size - 1];
  }
  const first = Number(m[1]);
  if (m[2] && Number(m[2]) < first) return null;
  if (first >= size) return "none";
  return [first, m[2] ? Math.min(Number(m[2]), size - 1) : size - 1];
}

/** `attachment` with the name for every client: ASCII, and RFC 5987 for the rest of it. */
export function contentDisposition(name: string): string {
  const ascii = name.normalize("NFD").replace(/\p{M}/gu, "").replace(/[^\x20-\x7e]/g, "_").replace(/["\\%]/g, "_");
  const utf8 = encodeURIComponent(name).replace(/['()*]/g, (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`);
  return `attachment; filename="${ascii}"; filename*=UTF-8''${utf8}`;
}

/** Whether an `If-None-Match` names the tag. */
function matches(header: string | null, etag: string): boolean {
  return !!header && header.split(",").some((t) => t.trim() === "*" || t.trim().replace(/^W\//, "") === etag);
}

export async function serveContents(req: Request, familyId: string, file: { hash: string; name: string; size: number }): Promise<Response> {
  const etag = `"${file.hash}"`;
  const headers: Record<string, string> = {
    ...CORS,
    etag,
    "accept-ranges": "bytes",
    "cache-control": "private, no-cache",
    "content-type": "application/octet-stream",
    "content-disposition": contentDisposition(file.name),
    "content-security-policy": "default-src 'none'; sandbox",
    "x-content-type-options": "nosniff",
  };
  if (matches(req.headers.get("if-none-match"), etag)) return new Response(null, { status: 304, headers });
  // Open before anything else: a blob deleted from now on is still read to its end.
  const handle = await open(blobPath(familyId, file.hash)).catch((err: NodeJS.ErrnoException) => {
    if (err.code !== "ENOENT") throw err;
    console.error(`[files] the contents ${file.hash} of family ${familyId} are gone`);
    throw new HttpError(404, "The file's contents are missing on the server");
  });
  try {
    const { size } = await handle.stat();
    if (size !== file.size) {
      console.error(`[files] the contents ${file.hash} of family ${familyId} are damaged`);
      throw new HttpError(404, "The file's contents are missing on the server");
    }
    const ifRange = req.headers.get("if-range");
    const range = ifRange && ifRange.trim() !== etag ? null : parseRange(req.headers.get("range"), size);
    if (range === "none") {
      await handle.close();
      return new Response(null, { status: 416, headers: { ...CORS, "content-range": `bytes */${size}`, "x-content-type-options": "nosniff" } });
    }
    const [start, end] = range ?? [0, size - 1];
    headers["content-length"] = String(end - start + 1);
    if (range) headers["content-range"] = `bytes ${start}-${end}/${size}`;
    if (size === 0) {
      await handle.close();
      return new Response(new Uint8Array(0), { headers });
    }
    // Closes the file at its end, and when the client goes away.
    const stream = Readable.toWeb(handle.createReadStream({ start, end })) as ReadableStream<Uint8Array>;
    return new Response(stream, { status: range ? 206 : 200, headers });
  } catch (err) {
    await handle.close().catch(() => {});
    throw err;
  }
}
