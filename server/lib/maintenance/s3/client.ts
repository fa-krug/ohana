// A small client for S3-compatible storage (AWS, Cloudflare R2, Backblaze B2, MinIO, Hetzner, …):
// put, get, head, delete and list over fetch, signed with SigV4 (sigv4.ts). Only what all of them
// have: no checksum trailers, no streamed signatures, no batch deletes.
//
// Bodies are read from disk and sent in parts of PART_BYTES: what fits into one is a plain PUT, the
// rest a multipart upload. So at most one part is in memory, every request is signed with its
// body's hash and can simply be sent again, and an object exists only once all of it arrived.

import { createHash } from "node:crypto";
import { setTimeout as delay } from "node:timers/promises";
import { decodeEntities } from "@/lib/assistant/net";
import type { BackupS3Config } from "./config";
import { canonicalQuery, encodeKey, encodePart, sha256Hex, signedHeaders } from "./sigv4";

/** One part of an upload (S3 wants at least 5 MiB, and at most MAX_PARTS of them). */
export const PART_BYTES = 8 * 1024 * 1024;
const MAX_PARTS = 10_000;
/** How long a request may take: one part over a slow line. A download ends when nothing came for
 *  this long. */
const TIMEOUT_MS = 5 * 60_000;
const ATTEMPTS = 5;
const FIRST_WAIT_MS = 1000;
const MAX_WAIT_MS = 30_000;

/** What the service (or the way to it) answered; the message is safe to show. */
export class S3Error extends Error {
  /** `region`: where the storage says the bucket is, when it says so. */
  constructor(message: string, readonly status: number, readonly code = "", readonly region: string | null = null) {
    super(message);
    this.name = "S3Error";
  }
}

export interface S3Object {
  /** Without the configured prefix. */
  key: string;
  size: number;
  /** When it was stored, ms; null when the service doesn't say. */
  modified: number | null;
}

export interface S3ClientOptions {
  fetch?: typeof fetch;
  now?: () => Date;
  /** Waits between attempts (tests: not at all). */
  sleep?: (ms: number, signal?: AbortSignal) => Promise<unknown>;
  partBytes?: number;
  timeoutMs?: number;
  /** Ends every request, e.g. when the worker stops. */
  signal?: AbortSignal;
}

interface Request {
  method: "GET" | "PUT" | "HEAD" | "DELETE" | "POST";
  key?: string;
  query?: Record<string, string>;
  headers?: Record<string, string>;
  body?: Uint8Array;
}

const tag = (xml: string, name: string): string | null => {
  const found = new RegExp(`<${name}>([^<]*)</${name}>`).exec(xml);
  return found ? decodeEntities(found[1]) : null;
};

const retryable = (status: number) => status === 408 || status === 429 || status >= 500;

/** Why fetch failed, without the address: "ECONNREFUSED", "timed out". */
function networkReason(err: unknown): string {
  if (err instanceof Error && err.name === "TimeoutError") return "timed out";
  const cause = err instanceof Error ? (err.cause as { code?: unknown } | undefined) : undefined;
  return typeof cause?.code === "string" ? cause.code : "no connection";
}

/** Regroups a stream into buffers of exactly `size` bytes (the last one shorter; one empty one for
 *  an empty stream). */
async function* parts(source: AsyncIterable<Uint8Array>, size: number, total: number): AsyncGenerator<Buffer> {
  let part = Buffer.allocUnsafe(Math.min(size, total));
  let filled = 0;
  let seen = 0;
  for await (const chunk of source) {
    seen += chunk.length;
    if (seen > total) throw new Error("The file grew while it was read");
    for (let at = 0; at < chunk.length;) {
      if (filled === part.length) {
        yield part;
        part = Buffer.allocUnsafe(Math.min(size, total - (seen - chunk.length + at)));
        filled = 0;
      }
      const n = Math.min(part.length - filled, chunk.length - at);
      part.set(chunk.subarray(at, at + n), filled);
      filled += n;
      at += n;
    }
  }
  // The last part goes out only once the source has ended: it may still find its bytes wrong.
  if (seen !== total) throw new Error("The file shrank while it was read");
  yield part;
}

export class S3Client {
  private readonly fetch: typeof fetch;
  private readonly now: () => Date;
  private readonly sleep: (ms: number, signal?: AbortSignal) => Promise<unknown>;
  private readonly partBytes: number;
  private readonly timeoutMs: number;
  private readonly signal?: AbortSignal;
  private readonly host: string;
  private readonly origin: string;
  /** Before the key: the endpoint's own path and, path style, the bucket. */
  private readonly base: string;

  constructor(private readonly config: BackupS3Config, opts: S3ClientOptions = {}) {
    this.fetch = opts.fetch ?? fetch;
    this.now = opts.now ?? (() => new Date());
    this.sleep = opts.sleep ?? ((ms, signal) => delay(ms, undefined, { signal }));
    this.partBytes = opts.partBytes ?? PART_BYTES;
    this.timeoutMs = opts.timeoutMs ?? TIMEOUT_MS;
    this.signal = opts.signal;
    const url = new URL(config.endpoint);
    const path = url.pathname.replace(/\/+$/, "");
    this.host = config.pathStyle ? url.host : `${config.bucket}.${url.host}`;
    this.origin = `${url.protocol}//${this.host}`;
    this.base = config.pathStyle ? `${path}/${encodePart(config.bucket)}` : path;
  }

  private fullKey(key: string): string {
    return this.config.prefix ? `${this.config.prefix}/${key}` : key;
  }

  /** Stores an object of exactly `size` bytes. Nothing is stored when the source fails or has
   *  another length. */
  async put(key: string, source: AsyncIterable<Uint8Array>, size: number): Promise<void> {
    if (size <= this.partBytes) {
      for await (const body of parts(source, this.partBytes, size)) {
        await this.done({ method: "PUT", key, body });
      }
      return;
    }
    // Every part but the last has the same size (R2 insists).
    const partBytes = Math.max(this.partBytes, Math.ceil(size / MAX_PARTS));
    const started = await this.text({ method: "POST", key, query: { uploads: "" } });
    const uploadId = tag(started, "UploadId");
    if (!uploadId) throw new S3Error("The storage didn't start a multipart upload", 200);
    try {
      const etags: string[] = [];
      for await (const body of parts(source, partBytes, size)) {
        const res = await this.request({
          method: "PUT", key, body, query: { partNumber: String(etags.length + 1), uploadId },
        });
        await res.body?.cancel();
        const etag = res.headers.get("etag");
        if (!etag) throw new S3Error("The storage didn't confirm a part of the upload", res.status);
        etags.push(etag);
      }
      await this.complete(key, uploadId, etags, size);
    } catch (err) {
      // Parts of an upload that never ends are kept (and paid for): take them back. With the worker
      // stopping there is no time left: the bucket's lifecycle rule does it (docs/self-hosting.md).
      if (!this.signal?.aborted) {
        await this.done({ method: "DELETE", key, query: { uploadId } }).catch(() => undefined);
      }
      throw err;
    }
  }

  private async complete(key: string, uploadId: string, etags: string[], size: number): Promise<void> {
    const list = etags
      .map((etag, i) => `<Part><PartNumber>${i + 1}</PartNumber><ETag>${etag.replace(/&/g, "&amp;").replace(/</g, "&lt;")}</ETag></Part>`)
      .join("");
    try {
      const answer = await this.text({
        method: "POST",
        key,
        query: { uploadId },
        headers: { "content-type": "application/xml" },
        body: Buffer.from(`<CompleteMultipartUpload xmlns="http://s3.amazonaws.com/doc/2006-03-01/">${list}</CompleteMultipartUpload>`),
      });
      // S3 may answer 200 and say only in the body that it failed.
      if (/<Error>/.test(answer)) {
        throw new S3Error(`The storage refused the upload: ${tag(answer, "Code") ?? "unknown"}`, 200, tag(answer, "Code") ?? "");
      }
    } catch (err) {
      // A repeated request whose first answer got lost finds the upload gone, and the object there.
      if (!(err instanceof S3Error) || err.code !== "NoSuchUpload" || (await this.head(key))?.size !== size) throw err;
    }
  }

  /** The object's bytes; null when there is none. The stream fails when the connection does: read it
   *  to a temporary place and ask again. `cancel` ends a download that isn't wanted any more. */
  async get(key: string): Promise<{ size: number; body: AsyncIterable<Uint8Array>; cancel: () => void } | null> {
    const idle = new AbortController();
    const res = await this.request({ method: "GET", key }, idle.signal).catch(notFound);
    if (!res) return null;
    const size = Number(res.headers.get("content-length") ?? NaN);
    return { size, body: this.read(res, idle, size), cancel: () => idle.abort(new S3Error("Cancelled", 0)) };
  }

  private async *read(res: Response, idle: AbortController, size: number): AsyncGenerator<Uint8Array> {
    if (!res.body) return;
    const stalled = () => idle.abort(new S3Error("The storage stopped sending", 0));
    let timer = setTimeout(() => stalled(), this.timeoutMs);
    let seen = 0;
    try {
      for await (const chunk of res.body as unknown as AsyncIterable<Uint8Array>) {
        clearTimeout(timer);
        seen += chunk.length;
        yield chunk;
        timer = setTimeout(() => stalled(), this.timeoutMs);
      }
      if (Number.isFinite(size) && seen !== size) throw new S3Error("The download ended early", 0);
    } catch (err) {
      if (err instanceof S3Error || this.signal?.aborted) throw err;
      throw new S3Error(`The download broke off: ${networkReason(err)}`, 0);
    } finally {
      clearTimeout(timer);
    }
  }

  async head(key: string): Promise<{ size: number } | null> {
    const res = await this.request({ method: "HEAD", key }).catch(notFound);
    return res ? { size: Number(res.headers.get("content-length") ?? NaN) } : null;
  }

  /** Deletes an object; fine when it is gone already. */
  async delete(key: string): Promise<void> {
    await this.done({ method: "DELETE", key }).catch(notFound);
  }

  /** Every object whose key begins with `prefix` (which is below the configured one), page by page. */
  async *list(prefix: string): AsyncGenerator<S3Object> {
    const strip = this.fullKey("").length;
    let token: string | null = null;
    do {
      const query: Record<string, string> = { "list-type": "2", prefix: this.fullKey(prefix) };
      if (token) query["continuation-token"] = token;
      const xml: string = await this.text({ method: "GET", query });
      // A captive portal's or proxy's page would read as an empty bucket.
      if (!/<ListBucketResult[\s>]/.test(xml)) throw new S3Error("The storage's answer isn't a list of objects", 200);
      for (const [, item] of xml.matchAll(/<Contents>([\s\S]*?)<\/Contents>/g)) {
        const key = tag(item, "Key");
        if (key) yield { key: key.slice(strip), size: Number(tag(item, "Size")), modified: Date.parse(tag(item, "LastModified") ?? "") || null };
      }
      const more = tag(xml, "IsTruncated") === "true";
      token = more ? tag(xml, "NextContinuationToken") : null;
      if (more && !token) throw new S3Error("The storage's list of objects breaks off", 200);
    } while (token);
  }

  private async text(req: Request): Promise<string> {
    return (await this.request(req)).text();
  }

  private async done(req: Request): Promise<void> {
    await (await this.request(req)).body?.cancel();
  }

  /** Sends a request, again after a network failure, a 429 or a 5xx; throws S3Error unless the
   *  answer is a 2xx. */
  private async request(req: Request, idle?: AbortSignal): Promise<Response> {
    for (let attempt = 1; ; attempt++) {
      this.signal?.throwIfAborted();
      let failure: S3Error;
      let retryAfter = 0;
      try {
        const res = await this.send(req, idle);
        if (res.ok) return res;
        failure = await this.failure(req, res);
        retryAfter = Number(res.headers.get("retry-after")) * 1000 || 0;
      } catch (err) {
        this.signal?.throwIfAborted();
        failure = new S3Error(`The storage can't be reached: ${networkReason(err)}`, 0);
      }
      if ((failure.status !== 0 && !retryable(failure.status)) || attempt >= ATTEMPTS) throw failure;
      const wait = FIRST_WAIT_MS * 2 ** (attempt - 1) * (0.75 + Math.random() / 2);
      await this.sleep(Math.min(MAX_WAIT_MS, Math.max(wait, retryAfter)), this.signal)
        .catch(() => undefined); // stopped: the loop's start says so
    }
  }

  private async send(req: Request, idle?: AbortSignal): Promise<Response> {
    const path = req.key === undefined ? `${this.base}/` : `${this.base}/${encodeKey(this.fullKey(req.key))}`;
    const query = canonicalQuery(req.query ?? {});
    const headers: Record<string, string> = { ...req.headers };
    // Buckets with an object lock ask for it; the signature covers the body's SHA-256 anyway.
    // leuchtfeuer:ignore opengrep:leuchtfeuer.js.weak-hash S3 defines this header as MD5; it finds transfer errors, the signed SHA-256 protects the body
    if (req.body) headers["content-md5"] = createHash("md5").update(req.body).digest("base64");
    const signed = signedHeaders(
      this.config,
      { method: req.method, host: this.host, path, query, headers, bodyHash: sha256Hex(req.body ?? "") },
      this.now(),
    );
    const timeout = new AbortController();
    const timer = setTimeout(() => timeout.abort(new DOMException("timed out", "TimeoutError")), this.timeoutMs);
    const signals = [timeout.signal, this.signal, idle].filter((s) => s !== undefined);
    try {
      // A redirect is never followed: the signature is only good for this host.
      const res = await this.fetch(`${this.origin}${path}${query && `?${query}`}`, {
        method: req.method, headers: signed, body: req.body as BodyInit | undefined, redirect: "manual", signal: AbortSignal.any(signals),
      });
      if (idle || !res.ok || !res.body || req.method !== "GET" && req.method !== "POST") return res;
      // Short answers are read within the timeout and the retries; downloads have their own.
      return new Response(await res.text(), { status: res.status, headers: res.headers });
    } finally {
      clearTimeout(timer);
    }
  }

  private async failure(req: Request, res: Response): Promise<S3Error> {
    const xml = await res.text().catch(() => "");
    const code = tag(xml, "Code") ?? "";
    // Only code and message: the rest of S3's answer repeats the request and the access key's id.
    const message = tag(xml, "Message")?.slice(0, 160) ?? "";
    // A redirect's header, or a refused signature's <Region> ("expecting 'eu-west-1'").
    const region = res.headers.get("x-amz-bucket-region") ?? tag(xml, "Region");
    const hint = res.status >= 300 && res.status < 400 && region ? `; the bucket is in ${region} (the backup's region)` : "";
    const why = [code, message].filter(Boolean).join(": ");
    return new S3Error(`The storage refused ${req.method}: ${res.status}${why && ` ${why}`}${hint}`, res.status, code, region);
  }
}

function notFound(err: unknown): null {
  // "NoSuchBucket" is a 404 too, but not an object that is missing.
  if (err instanceof S3Error && err.status === 404 && err.code !== "NoSuchBucket") return null;
  throw err;
}
