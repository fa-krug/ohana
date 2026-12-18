import { randomBytes } from "node:crypto";
import { describe, expect, it } from "vitest";
import { S3Client } from "@/lib/maintenance/s3/client";
import { backupConfig, backupConfigOf, backupConfigured, configWarnings } from "@/lib/maintenance/s3/config";
import { settingsWith } from "@/lib/settings/schema";
import { decrypt, DecryptError, encrypt, encryptedSize, CHUNK_BYTES, HEADER_BYTES } from "@/lib/maintenance/s3/crypto";
import { blobHash, isBackedUp } from "@/lib/maintenance/s3/objects";
import { canonicalQuery, encodeKey, sha256Hex, signedHeaders } from "@/lib/maintenance/s3/sigv4";
import { FakeS3, S3_CONFIG, s3Error } from "@/lib/test/s3";

async function* stream(...chunks: Uint8Array[]): AsyncGenerator<Uint8Array> {
  yield* chunks;
}
async function collect(source: AsyncIterable<Uint8Array>): Promise<Buffer> {
  const chunks: Uint8Array[] = [];
  for await (const chunk of source) chunks.push(chunk);
  return Buffer.concat(chunks);
}
/** The bytes in pieces of uneven sizes. */
function cut(bytes: Buffer, size: number): Buffer[] {
  const list = [];
  for (let at = 0; at < bytes.length; at += size) list.push(bytes.subarray(at, at + size));
  return list;
}

describe("the signature", () => {
  // The examples of docs.aws.amazon.com/AmazonS3/latest/API/sig-v4-header-based-auth.html, with
  // AWS's published example keys.
  const keys = {
    accessKeyId: "AKIAIOSFODNN7EXAMPLE",
    secretAccessKey: ["wJalrXUtnFEMI", "K7MDENG", "bPxRfiCYEXAMPLEKEY"].join("/"),
    region: "us-east-1",
  };
  const now = new Date("2013-05-24T00:00:00Z");
  const sign = (method: string, path: string, query: Record<string, string>, headers: Record<string, string>, body = "") =>
    signedHeaders(keys, {
      method, host: "examplebucket.s3.amazonaws.com", path, query: canonicalQuery(query), headers, bodyHash: sha256Hex(body),
    }, now).authorization;

  it("is the one AWS publishes for a GET, a PUT and two queries", () => {
    expect(sign("GET", "/test.txt", {}, { range: "bytes=0-9" })).toBe(
      "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, "
      + "SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, "
      + "Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41",
    );
    expect(sign(
      "PUT", `/${encodeKey("test$file.text")}`, {},
      { date: "Fri, 24 May 2013 00:00:00 GMT", "x-amz-storage-class": "REDUCED_REDUNDANCY" }, "Welcome to Amazon S3.",
    )).toContain("Signature=98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd");
    expect(sign("GET", "/", { lifecycle: "" }, {}))
      .toContain("Signature=fea454ca298b7da1c68078a5d1bdbfbbe0d65c699e0f91ac7a200a0136783543");
    expect(sign("GET", "/", { prefix: "J", "max-keys": "2" }, {}))
      .toContain("Signature=34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7");
  });

  it("encodes what SigV4 wants encoded", () => {
    expect(encodeKey("a b/ü(1)'*!.db")).toBe("a%20b/%C3%BC%281%29%27%2A%21.db");
    expect(canonicalQuery({ uploadId: "a/b&c", partNumber: "1" })).toBe("partNumber=1&uploadId=a%2Fb%26c");
  });
});

describe("the client", () => {
  const waits: number[] = [];
  const make = (s3: FakeS3, opts = {}) => {
    waits.length = 0;
    return new S3Client(s3.config, { fetch: s3.fetch, sleep: async (ms: number) => waits.push(ms), ...opts });
  };

  it.each([true, false])("stores, reads and deletes (path style: %s)", async (pathStyle) => {
    const s3 = new FakeS3({ ...S3_CONFIG, pathStyle });
    const client = make(s3);
    await client.put("a b/ü(1).txt", stream(Buffer.from("hel"), Buffer.from("lo")), 5);
    await client.put("empty", stream(), 0);
    expect(s3.keys()).toEqual(["a b/ü(1).txt", "empty"]);
    expect(await client.head("a b/ü(1).txt")).toEqual({ size: 5 });
    expect((await collect((await client.get("a b/ü(1).txt"))!.body)).toString()).toBe("hello");
    expect(await client.head("nothing")).toBeNull();
    expect(await client.get("nothing")).toBeNull();
    await client.delete("empty");
    await client.delete("empty");
    expect(s3.keys()).toEqual(["a b/ü(1).txt"]);
  });

  it("uploads what doesn't fit into one part in equal parts", async () => {
    const s3 = new FakeS3();
    const client = make(s3, { partBytes: 100 });
    for (const size of [100, 101, 200, 250]) {
      const bytes = randomBytes(size);
      await client.put(`f${size}`, stream(...cut(bytes, 33)), size);
      expect(s3.objects.get(`ohana/f${size}`)).toEqual(bytes);
    }
    expect(s3.requests.filter((r) => r.query.has("partNumber")).map((r) => r.bytes)).toEqual([100, 1, 100, 100, 100, 100, 50]);
    expect(s3.uploads.size).toBe(0);
  });

  it("stores nothing when the source fails or has another length", async () => {
    const s3 = new FakeS3();
    const client = make(s3, { partBytes: 100 });
    await expect(client.put("short", stream(randomBytes(240)), 250)).rejects.toThrow("shrank");
    await expect(client.put("long", stream(randomBytes(260)), 250)).rejects.toThrow("grew");
    await expect(client.put("small", stream(randomBytes(9)), 10)).rejects.toThrow("shrank");
    async function* broken() {
      yield randomBytes(250);
      throw new Error("disk error");
    }
    await expect(client.put("broken", broken(), 250)).rejects.toThrow("disk error");
    expect(s3.objects.size).toBe(0);
    expect(s3.uploads.size).toBe(0); // aborted
  });

  it("notices a multipart upload refused with a 200, and one finished whose answer got lost", async () => {
    const s3 = new FakeS3();
    const client = make(s3, { partBytes: 10 });
    const completes = (r: { method: string; query: URLSearchParams }) => r.method === "POST" && r.query.has("uploadId");
    s3.intercept = (r) => (completes(r) ? new Response("<Error><Code>InternalError</Code></Error>") : undefined);
    await expect(client.put("a", stream(randomBytes(25)), 25)).rejects.toThrow("InternalError");
    const bytes = randomBytes(25);
    s3.intercept = (r) => {
      if (!completes(r)) return undefined;
      s3.objects.set("ohana/a", bytes);
      return s3Error(404, "NoSuchUpload");
    };
    await client.put("a", stream(bytes), 25);
  });

  it("lists every page", async () => {
    const s3 = new FakeS3();
    s3.pageSize = 3;
    const at = new Date("2026-11-01T03:04:05Z");
    s3.now = () => at;
    for (let i = 0; i < 8; i++) s3.objects.set(`ohana/db/${i}&<`, Buffer.alloc(i));
    s3.objects.set("ohana/media/x", Buffer.alloc(1));
    const found = [];
    for await (const object of make(s3).list("db/")) found.push(object);
    expect(found).toEqual([...Array(8).keys()].map((i) => ({ key: `db/${i}&<`, size: i, modified: at.getTime() })));
    expect(s3.count("GET")).toBe(3);
    s3.intercept = () => new Response("<html>Sign in to the Wi-Fi</html>");
    await expect(make(s3).list("db/").next()).rejects.toThrow("isn't a list");
  });

  it("tries again after a 5xx, a 429 or no connection, waiting longer each time", async () => {
    const s3 = new FakeS3();
    const answers = [s3Error(503, "SlowDown"), new Response("", { status: 429, headers: { "retry-after": "20" } }), new TypeError("fetch failed")];
    s3.intercept = () => answers.shift();
    await make(s3).put("a", stream(Buffer.from("x")), 1);
    expect(s3.keys()).toEqual(["a"]);
    expect(waits).toHaveLength(3);
    expect(waits[1]).toBe(20_000);
    expect(waits[2]).toBeGreaterThan(waits[0]);
  });

  it("gives up in the end, and at once when refused, without telling the keys", async () => {
    const s3 = new FakeS3();
    s3.intercept = () => Object.assign(new TypeError("fetch failed"), { cause: { code: "ECONNREFUSED" } });
    await expect(make(s3).head("a")).rejects.toThrow("The storage can't be reached: ECONNREFUSED");
    expect(s3.count()).toBe(5);
    s3.forget();
    const wrong = new S3Client({ ...S3_CONFIG, secretAccessKey: "other" }, { fetch: s3.fetch });
    const err = await wrong.delete("a").catch((e: Error) => e);
    expect(String(err)).toBe("S3Error: The storage refused DELETE: 403 SignatureDoesNotMatch: The request signature doesn't match");
    s3.intercept = () => new Response("", { status: 301, headers: { "x-amz-bucket-region": "eu-west-1" } });
    await expect(make(s3).get("a")).rejects.toThrow("the bucket is in eu-west-1 (the backup's region)");
    s3.intercept = () => s3Error(404, "NoSuchBucket", "gone");
    await expect(make(s3).get("a")).rejects.toThrow("NoSuchBucket");
  });

  it("ends a request that takes too long and a download that stalls", async () => {
    const hang = ((_: string, init: RequestInit) => new Promise((_resolve, reject) => {
      init.signal!.addEventListener("abort", () => reject(init.signal!.reason));
    })) as typeof fetch;
    await expect(new S3Client(S3_CONFIG, { fetch: hang, timeoutMs: 5, sleep: async () => {} }).head("a"))
      .rejects.toThrow("The storage can't be reached: timed out");

    const stalls = (async (_: string, init: RequestInit) => new Response(new ReadableStream({
      start(controller) {
        controller.enqueue(new Uint8Array(3));
        init.signal!.addEventListener("abort", () => controller.error(init.signal!.reason));
      },
    }))) as unknown as typeof fetch;
    const got = await new S3Client(S3_CONFIG, { fetch: stalls, timeoutMs: 20 }).get("a");
    await expect(collect(got!.body)).rejects.toThrow("stopped sending");
  });

  it("notices a download that ends early", async () => {
    const short = (async () => new Response("abc", { headers: { "content-length": "5" } })) as unknown as typeof fetch;
    const got = await new S3Client(S3_CONFIG, { fetch: short }).get("a");
    await expect(collect(got!.body)).rejects.toThrow("ended early");
  });

  it("stops between attempts", async () => {
    const s3 = new FakeS3();
    const abort = new AbortController();
    s3.intercept = () => {
      abort.abort("stop");
      return s3Error(500, "InternalError");
    };
    await expect(new S3Client(S3_CONFIG, { fetch: s3.fetch, signal: abort.signal }).head("a")).rejects.toBe("stop");
    expect(s3.count()).toBe(1);
  });
});

describe("the encryption", () => {
  const key = randomBytes(32);
  const seal = async (name: string, bytes: Buffer, pieces = 10_000) => collect(encrypt(key, name, stream(...cut(bytes, pieces))));
  const unseal = async (bytes: Buffer, k = key, pieces = 7777) => {
    const { name, body } = await decrypt(k, stream(...cut(bytes, pieces)));
    return { name, bytes: await collect(body) };
  };

  it("gives back what went in, at every length around a chunk's", async () => {
    const name = "media/files/fam/ab/ü";
    const start = 2 + Buffer.byteLength(name);
    for (const size of [0, 1, CHUNK_BYTES - start - 1, CHUNK_BYTES - start, CHUNK_BYTES - start + 1, 2 * CHUNK_BYTES - start, 200_000]) {
      const bytes = randomBytes(size);
      const sealed = await seal(name, bytes);
      expect(sealed.length).toBe(encryptedSize(name, size));
      expect(await unseal(sealed)).toEqual({ name, bytes });
    }
    const long = "n".repeat(65_535); // reaches into the second chunk
    expect(await unseal(await seal(long, Buffer.from("x")))).toEqual({ name: long, bytes: Buffer.from("x") });
  });

  it("never makes the same object twice", async () => {
    const bytes = Buffer.from("same");
    expect((await seal("a", bytes)).equals(await seal("a", bytes))).toBe(false);
  });

  it("refuses another key and anything changed, cut off, swapped or added", async () => {
    const sealed = await seal("a", randomBytes(3 * CHUNK_BYTES - 3 + 100)); // three full chunks and a rest
    const full = CHUNK_BYTES + 16;
    const chunk = (i: number) => sealed.subarray(HEADER_BYTES + i * full, HEADER_BYTES + (i + 1) * full);
    const header = sealed.subarray(0, HEADER_BYTES);
    const flipped = (at: number) => {
      const copy = Buffer.from(sealed);
      copy[at] ^= 1;
      return copy;
    };
    await expect(unseal(sealed, randomBytes(32))).rejects.toThrow(DecryptError);
    const wrong = [
      flipped(0), flipped(7), flipped(20), flipped(HEADER_BYTES), flipped(HEADER_BYTES + full + 5), flipped(sealed.length - 1),
      sealed.subarray(0, sealed.length - 1), // the end cut off
      sealed.subarray(0, HEADER_BYTES + 3 * full), // the last chunk missing
      sealed.subarray(0, HEADER_BYTES + full),
      sealed.subarray(0, HEADER_BYTES),
      sealed.subarray(0, 10),
      Buffer.alloc(0),
      Buffer.concat([header, chunk(1), chunk(0), chunk(2), chunk(3)]),
      Buffer.concat([header, chunk(0), chunk(2), chunk(3)]),
      Buffer.concat([sealed, chunk(3)]),
      Buffer.concat([sealed, Buffer.alloc(1)]),
    ];
    for (const bytes of wrong) await expect(unseal(bytes)).rejects.toThrow(DecryptError);
  });
});

describe("the settings", () => {
  const env = {
    BACKUP_S3_ENDPOINT: "https://s3.example.com/", BACKUP_S3_BUCKET: "b",
    BACKUP_S3_ACCESS_KEY_ID: "id", BACKUP_S3_SECRET_ACCESS_KEY: "hush-hush",
  };

  it("are off without any, and have defaults", () => {
    expect(backupConfig({})).toBeNull();
    expect(backupConfig({ BACKUP_S3_ENDPOINT: "", BACKUP_S3_REGION: "x", BACKUP_S3_PATH_STYLE: "true" })).toBeNull();
    expect(backupConfig(env)).toEqual({
      endpoint: "https://s3.example.com", bucket: "b", region: "us-east-1", prefix: "", accessKeyId: "id",
      secretAccessKey: "hush-hush", pathStyle: true, encryptionKey: null,
    });
    const key = randomBytes(32);
    for (const text of [key.toString("base64"), key.toString("hex")]) {
      expect(backupConfig({ ...env, BACKUP_S3_PREFIX: "/a/b/", BACKUP_S3_PATH_STYLE: "false", BACKUP_S3_ENCRYPTION_KEY: text }))
        .toMatchObject({ prefix: "a/b", pathStyle: false, encryptionKey: key });
    }
  });

  it("say what is missing or wrong, never a secret", () => {
    expect(() => backupConfig({ BACKUP_S3_ENDPOINT: "https://x.example", BACKUP_S3_BUCKET: "b" }))
      .toThrow("The backup isn't set up completely: BACKUP_S3_ACCESS_KEY_ID, BACKUP_S3_SECRET_ACCESS_KEY missing");
    expect(() => backupConfig({ BACKUP_S3_ENCRYPTION_KEY: "x" })).toThrow("BACKUP_S3_ENDPOINT");
    expect(() => backupConfig({ ...env, BACKUP_S3_ENCRYPTION_KEY: "my-passphrase" })).toThrow(/^(?!.*my-passphrase).*32 random bytes/);
    for (const endpoint of ["s3.example.com", "ftp://x.example", "https://id:secret@x.example", "https://x.example/?a=b"]) {
      expect(() => backupConfig({ ...env, BACKUP_S3_ENDPOINT: endpoint })).toThrow("BACKUP_S3_ENDPOINT");
    }
    expect(() => backupConfig({ ...env, BACKUP_S3_PREFIX: "../x" })).toThrow("BACKUP_S3_PREFIX");
  });

  it("count as set up only when they are whole (the server's settings; a key alone is off there)", () => {
    const s3 = { endpoint: "https://s3.example.com", bucket: "b", accessKeyId: "id", secretAccessKey: "hush-hush" };
    expect(backupConfigured(settingsWith({ backup: { s3 } }))).toBe(true);
    expect(backupConfigured(settingsWith({ backup: { s3: { ...s3, bucket: null } } }))).toBe(false);
    expect(backupConfigured()).toBe(false);
    const key = randomBytes(32).toString("base64");
    expect(backupConfigOf(settingsWith({ backup: { s3: { encryptionKey: key } } }).backup.s3)).toBeNull();
    expect(() => backupConfigOf(settingsWith({ backup: { s3: { ...s3, accessKeyId: null } } }).backup.s3))
      .toThrow("The backup isn't set up completely: access key ID missing");
  });

  it("warn about plain http to a host on the internet only", () => {
    const warns = (endpoint: string) => configWarnings(backupConfig({ ...env, BACKUP_S3_ENDPOINT: endpoint })!).length;
    expect(["http://minio:9000", "http://192.168.1.5:9000", "http://localhost:9000", "http://nas.local", "http://nas.home.arpa", "https://s3.example.com"].map(warns))
      .toEqual([0, 0, 0, 0, 0, 0]);
    expect(warns("http://s3.example.com")).toBe(1);
  });
});

describe("what is backed up", () => {
  it("is everything but hidden, unfinished and temporary files", () => {
    const hash = "ab".repeat(32);
    for (const path of ["recipes/1_2.webp", "members/f/a_original.webp", `files/fam/ab/${hash}`]) expect(isBackedUp(path), path).toBe(true);
    for (const path of [
      "knowledge/f/1.jpg", "assistant/f/c/1.jpg", "recipes/.x", "recipes/x.tmp", ".backed-up", `files/fam/ba/${hash}`,
      `files/fam/ab/${hash}.part`, `files/fam/.tmp/${hash}`, "files/fam/notes.txt", "../x", "recipes/../../x", "/etc/passwd", "recipes//x", "a\\..\\b", "",
    ]) expect(isBackedUp(path), path).toBe(false);
    expect(blobHash(`files/fam/ab/${hash}`)).toBe(hash);
    expect(blobHash("recipes/1.webp")).toBeNull();
  });
});
