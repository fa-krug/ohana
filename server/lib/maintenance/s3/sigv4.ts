// AWS Signature Version 4 for S3, which every compatible service checks. Only what the client
// needs: header signing with the body's SHA-256. Tested against the examples AWS publishes
// (docs.aws.amazon.com/AmazonS3/latest/API/sig-v4-header-based-auth.html).

import { createHash, createHmac } from "node:crypto";

export interface SigningKeys {
  accessKeyId: string;
  secretAccessKey: string;
  region: string;
}

export const sha256Hex = (data: string | Uint8Array): string => createHash("sha256").update(data).digest("hex");

const hmac = (key: string | Buffer, data: string): Buffer => createHmac("sha256", key).update(data).digest();

/** Percent-encoding as SigV4 wants it: everything but A–Z a–z 0–9 - . _ ~. */
export function encodePart(s: string): string {
  return encodeURIComponent(s).replace(/[!'()*]/g, (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`);
}

/** A key as a path: its parts encoded, its slashes kept. */
export const encodeKey = (key: string): string => key.split("/").map(encodePart).join("/");

/** The query in the order and encoding that is signed; send exactly this string. */
export function canonicalQuery(query: Record<string, string>): string {
  return Object.entries(query)
    .map(([k, v]) => [encodePart(k), encodePart(v)] as const)
    .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
    .map(([k, v]) => `${k}=${v}`)
    .join("&");
}

/** The time as SigV4 writes it: 20130524T000000Z. */
export const amzDate = (now: Date): string => now.toISOString().replace(/[-:]|\.\d{3}/g, "");

/** The headers to send, `authorization` among them. `headers` (lower-case names) are all signed;
 *  `host` is only signed: fetch sets it itself. `path` is the encoded path. */
export function signedHeaders(
  keys: SigningKeys,
  req: { method: string; host: string; path: string; query: string; headers?: Record<string, string>; bodyHash: string },
  now: Date,
): Record<string, string> {
  const date = amzDate(now);
  const headers: Record<string, string> = {
    ...req.headers,
    "x-amz-content-sha256": req.bodyHash,
    "x-amz-date": date,
  };
  const all = Object.entries({ ...headers, host: req.host }).sort(([a], [b]) => (a < b ? -1 : 1));
  const names = all.map(([name]) => name).join(";");
  const canonical = [
    req.method,
    req.path,
    req.query,
    ...all.map(([name, v]) => `${name}:${v.trim().replace(/ +/g, " ")}`),
    "",
    names,
    req.bodyHash,
  ].join("\n");
  const scope = `${date.slice(0, 8)}/${keys.region}/s3/aws4_request`;
  const toSign = ["AWS4-HMAC-SHA256", date, scope, sha256Hex(canonical)].join("\n");
  const signingKey = [keys.region, "s3", "aws4_request"].reduce<Buffer>(
    (key, part) => hmac(key, part),
    hmac(`AWS4${keys.secretAccessKey}`, date.slice(0, 8)),
  );
  const signature = createHmac("sha256", signingKey).update(toSign).digest("hex");
  return {
    ...headers,
    authorization: `AWS4-HMAC-SHA256 Credential=${keys.accessKeyId}/${scope}, SignedHeaders=${names}, Signature=${signature}`,
  };
}
