// JSON answers go out gzipped: a year of the calendar, the week ahead or a page of transactions is
// a tenth of its size or less then, which is most of what an app on a phone's connection waits for.
// Only whole JSON bodies: never streams (the assistant's events, the recipe generation's NDJSON),
// photos, nor the family's files (their ETag, ranges and length are the file's).

import { promisify } from "node:util";
import { constants, gzip } from "node:zlib";
import type { MiddlewareHandler } from "hono";

const gzipAsync = promisify(gzip);

/** Smaller bodies fit a packet anyway. */
export const COMPRESS_FROM_BYTES = 1400;

/** Whether an Accept-Encoding header takes gzip ("gzip;q=0" doesn't). */
export function acceptsGzip(header: string | undefined): boolean {
  for (const part of (header ?? "").toLowerCase().split(",")) {
    const [name, ...params] = part.split(";").map((s) => s.trim());
    if (name !== "gzip" && name !== "*") continue;
    const q = params.find((p) => p.startsWith("q="));
    return q === undefined || Number(q.slice(2)) > 0;
  }
  return false;
}

function isPlainJson(res: Response): boolean {
  const type = (res.headers.get("content-type") ?? "").split(";")[0].trim().toLowerCase();
  return (
    type === "application/json" &&
    res.body !== null &&
    !["content-encoding", "content-disposition", "content-range", "etag"].some((h) => res.headers.has(h))
  );
}

export function compressJson(): MiddlewareHandler {
  return async (c, next) => {
    await next();
    if (c.req.method === "HEAD" || !isPlainJson(c.res) || !acceptsGzip(c.req.header("accept-encoding"))) return;
    const { status, statusText } = c.res;
    const headers = new Headers(c.res.headers);
    const plain = Buffer.from(await c.res.arrayBuffer());
    let body = plain;
    if (plain.length >= COMPRESS_FROM_BYTES) {
      body = await gzipAsync(plain, { level: constants.Z_BEST_SPEED + 3 });
      headers.set("Content-Encoding", "gzip");
    }
    headers.append("Vary", "Accept-Encoding");
    headers.set("Content-Length", String(body.length));
    // Cleared first: set over the old one, Hono would copy that one's headers onto the new.
    c.res = undefined;
    c.res = new Response(new Uint8Array(body), { status, statusText, headers });
  };
}
