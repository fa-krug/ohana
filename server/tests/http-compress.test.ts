// JSON answers are gzipped for clients that take it (http/compress.ts); streams, files and small
// answers go out as they are.

import { gunzipSync } from "node:zlib";
import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import { acceptsGzip, compressJson } from "@/http/compress";

const big = { rows: Array.from({ length: 200 }, (_, i) => ({ id: i, payee: "Bäcker" })) };
const json = JSON.stringify(big);

const app = new Hono();
app.use("/api/*", compressJson());
app.get("/api/big", () => Response.json(big, { status: 201, headers: { "X-Kept": "1" } }));
app.get("/api/small", () => Response.json({ ok: true }));
app.get("/api/file", () => new Response(json, { headers: { "Content-Type": "application/json", ETag: '"abc"' } }));
app.get("/api/stream", () => new Response(json, { headers: { "Content-Type": "application/x-ndjson" } }));
app.get("/api/events", () => new Response(json, { headers: { "Content-Type": "text/event-stream" } }));
app.delete("/api/none", () => new Response(null, { status: 204 }));

const gzip = { headers: { "Accept-Encoding": "gzip, deflate, br" } };

describe("compressJson", () => {
  it("gzips a JSON answer, keeping its status and headers", async () => {
    const res = await app.request("/api/big", gzip);
    expect(res.status).toBe(201);
    expect(res.headers.get("content-encoding")).toBe("gzip");
    expect(res.headers.get("content-type")).toBe("application/json");
    expect(res.headers.get("vary")).toBe("Accept-Encoding");
    expect(res.headers.get("x-kept")).toBe("1");
    const body = Buffer.from(await res.arrayBuffer());
    expect(res.headers.get("content-length")).toBe(String(body.length));
    expect(body.length).toBeLessThan(json.length / 5);
    expect(gunzipSync(body).toString()).toBe(json);
  });

  it("leaves it plain for a client that doesn't take gzip", async () => {
    const res = await app.request("/api/big");
    expect(res.headers.get("content-encoding")).toBeNull();
    expect(await res.text()).toBe(json);
  });

  it("leaves small answers, files, streams and empty answers as they are", async () => {
    const small = await app.request("/api/small", gzip);
    expect(small.headers.get("content-encoding")).toBeNull();
    expect(await small.json()).toEqual({ ok: true });
    for (const path of ["/api/file", "/api/stream", "/api/events"]) {
      const res = await app.request(path, gzip);
      expect(res.headers.get("content-encoding"), path).toBeNull();
      expect(await res.text(), path).toBe(json);
    }
    expect((await app.request("/api/none", { method: "DELETE", ...gzip })).status).toBe(204);
  });

  it("reads Accept-Encoding", () => {
    expect(acceptsGzip("br, gzip;q=0.5")).toBe(true);
    expect(acceptsGzip("*")).toBe(true);
    expect(acceptsGzip("gzip;q=0")).toBe(false);
    expect(acceptsGzip("br")).toBe(false);
    expect(acceptsGzip(undefined)).toBe(false);
  });
});
