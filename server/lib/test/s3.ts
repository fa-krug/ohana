// A bucket in memory behind fetch, for the backup's tests: it checks every request's signature
// against the address, headers and body that really arrived, and answers like S3 (ListObjectsV2 in
// pages, multipart uploads, errors as XML).

import { createHash } from "node:crypto";
import type { BackupS3Config } from "@/lib/maintenance/s3/config";
import { sha256Hex, signedHeaders } from "@/lib/maintenance/s3/sigv4";

export const S3_CONFIG: BackupS3Config = {
  endpoint: "https://s3.test", bucket: "family-backup", region: "eu-test-1", prefix: "ohana",
  accessKeyId: "TESTID", secretAccessKey: "test-only", pathStyle: true, encryptionKey: null,
};

const xml = (status: number, body: string) => new Response(`<?xml version="1.0" encoding="UTF-8"?>${body}`, { status });
export const s3Error = (status: number, code: string, message = "") =>
  xml(status, `<Error><Code>${code}</Code><Message>${message}</Message><AWSAccessKeyId>TESTID</AWSAccessKeyId></Error>`);

const escape = (s: string) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;");

export interface FakeRequest {
  method: string;
  /** With the configured prefix; "" for the bucket. */
  key: string;
  query: URLSearchParams;
  bytes: number;
}

export class FakeS3 {
  /** By key, with the prefix. */
  readonly objects = new Map<string, Buffer>();
  readonly uploads = new Map<string, { key: string; parts: Map<number, Buffer> }>();
  readonly requests: FakeRequest[] = [];
  pageSize = 1000;
  /** The clock objects are stored by. */
  now: () => Date = () => new Date();
  readonly stored = new Map<string, Date>();
  /** Answers instead of the bucket (an error to throw: no connection). */
  intercept: (req: FakeRequest) => Response | Error | undefined = () => undefined;
  private nextUpload = 1;

  constructor(readonly config: BackupS3Config = S3_CONFIG) {}

  /** How many requests of a kind came, since the last `forget`. */
  count(method?: string): number {
    return this.requests.filter((r) => !method || r.method === method).length;
  }

  forget(): void {
    this.requests.length = 0;
  }

  /** The keys without the prefix, sorted. */
  keys(): string[] {
    return [...this.objects.keys()].map((k) => k.slice(this.config.prefix.length + 1)).sort();
  }

  readonly fetch = (async (input: string, init: RequestInit) => {
    init.signal?.throwIfAborted();
    const body = init.body ? Buffer.from(init.body as Uint8Array) : Buffer.alloc(0);
    const url = new URL(input);
    const base = this.config.pathStyle ? `/${this.config.bucket}/` : "/";
    const host = this.config.pathStyle ? "s3.test" : `${this.config.bucket}.s3.test`;
    if (url.host !== host || !url.pathname.startsWith(base)) return s3Error(404, "NoSuchBucket");
    const refused = this.checkSignature(url, init, body);
    if (refused) return refused;
    const req = {
      method: init.method ?? "GET", key: decodeURIComponent(url.pathname.slice(base.length)), query: url.searchParams, bytes: body.length,
    };
    this.requests.push(req);
    const instead = this.intercept(req);
    if (instead instanceof Error) throw instead;
    return instead ?? this.answer(req, body);
  }) as typeof fetch;

  private checkSignature(url: URL, init: RequestInit, body: Buffer): Response | null {
    const headers = init.headers as Record<string, string>;
    const hash = headers["x-amz-content-sha256"];
    if (hash !== sha256Hex(body)) return s3Error(400, "XAmzContentSHA256Mismatch");
    if (headers["content-md5"] && headers["content-md5"] !== createHash("md5").update(body).digest("base64")) return s3Error(400, "BadDigest");
    const at = headers["x-amz-date"].replace(/^(\d{4})(\d\d)(\d\d)T(\d\d)(\d\d)(\d\d)Z$/, "$1-$2-$3T$4:$5:$6Z");
    const { authorization, "x-amz-content-sha256": _, "x-amz-date": __, ...rest } = headers;
    // Signed again from the address as it arrived: anything fetch or URL changed breaks it.
    const expected = signedHeaders(
      this.config,
      { method: init.method ?? "GET", host: url.host, path: url.pathname, query: url.search.slice(1), headers: rest, bodyHash: hash },
      new Date(at),
    ).authorization;
    return authorization === expected ? null : s3Error(403, "SignatureDoesNotMatch", "The request signature doesn't match");
  }

  private answer({ method, key, query }: FakeRequest, body: Buffer): Response {
    const uploadId = query.get("uploadId");
    if (!key && method === "GET") return this.list(query);
    if (method === "POST" && query.has("uploads")) {
      const id = `up&load/${this.nextUpload++}`;
      this.uploads.set(id, { key, parts: new Map() });
      return xml(200, `<InitiateMultipartUploadResult><UploadId>${escape(id)}</UploadId></InitiateMultipartUploadResult>`);
    }
    if (uploadId) return this.answerUpload({ method, key, query }, uploadId, body);
    if (method === "PUT") {
      this.objects.set(key, body);
      this.stored.set(key, this.now());
      return new Response(null, { status: 200 });
    }
    if (method === "DELETE") {
      this.objects.delete(key);
      return new Response(null, { status: 204 });
    }
    const object = this.objects.get(key);
    if (!object) return method === "HEAD" ? new Response(null, { status: 404 }) : s3Error(404, "NoSuchKey");
    const headers = { "content-length": String(object.length) };
    return new Response(method === "HEAD" ? null : new Uint8Array(object), { status: 200, headers });
  }

  /** A request of a multipart upload: a part, its end, or given up. */
  private answerUpload({ method, key, query }: Omit<FakeRequest, "bytes">, uploadId: string, body: Buffer): Response {
    const upload = this.uploads.get(uploadId);
    if (!upload || upload.key !== key) return s3Error(404, "NoSuchUpload");
    if (method === "DELETE") {
      this.uploads.delete(uploadId);
      return new Response(null, { status: 204 });
    }
    if (method === "PUT") {
      upload.parts.set(Number(query.get("partNumber")), body);
      return new Response(null, { status: 200, headers: { etag: `"${createHash("md5").update(body).digest("hex")}"` } });
    }
    const wanted = [...body.toString().matchAll(/<PartNumber>(\d+)<\/PartNumber><ETag>"([^"]+)"<\/ETag>/g)];
    const parts = wanted.map(([, n, etag]) => {
      const part = upload.parts.get(Number(n));
      return part && createHash("md5").update(part).digest("hex") === etag ? part : null;
    });
    const sizes = parts.map((p) => p?.length);
    if (!parts.length || parts.includes(null) || sizes.slice(0, -1).some((s) => s !== sizes[0])) return xml(200, "<Error><Code>InvalidPart</Code></Error>");
    this.objects.set(key, Buffer.concat(parts as Buffer[]));
    this.stored.set(key, this.now());
    this.uploads.delete(uploadId);
    return xml(200, "<CompleteMultipartUploadResult/>");
  }

  private list(query: URLSearchParams): Response {
    const after = query.get("continuation-token") ?? "";
    const keys = [...this.objects.keys()].filter((k) => k.startsWith(query.get("prefix") ?? "") && k > after).sort();
    const page = keys.slice(0, this.pageSize);
    const more = keys.length > page.length;
    const items = page.map((k) => `<Contents><Key>${escape(k)}</Key><LastModified>${(this.stored.get(k) ?? this.now()).toISOString()}</LastModified><Size>${this.objects.get(k)!.length}</Size></Contents>`).join("");
    return xml(200, `<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><IsTruncated>${more}</IsTruncated>${
      more ? `<NextContinuationToken>${escape(page[page.length - 1])}</NextContinuationToken>` : ""}${items}</ListBucketResult>`);
  }
}
