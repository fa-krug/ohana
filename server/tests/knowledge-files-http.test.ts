// Uploads and downloads of the family's files through a real HTTP server (http/app.ts): bodies
// stream in and out, and a client that goes away in the middle leaves nothing behind. Loopback only;
// skipped where a test mustn't listen on a port (a sandbox).

import { randomBytes } from "node:crypto";
import { readdirSync } from "node:fs";
import { type Server, createServer, request } from "node:http";
import type { AddressInfo } from "node:net";
import { join } from "node:path";
import { afterAll, beforeAll, expect, it, vi } from "vitest";

vi.hoisted(() => {
  process.env.DATABASE_FILE = ":memory:";
  delete process.env.APP_URL;
  delete process.env.DISABLED_MODULES;
});

import { serve } from "@hono/node-server";
import { migrate } from "drizzle-orm/better-sqlite3/migrator";
import { createApp } from "@/http/app";
import { createToken } from "@/lib/auth/tokens";
import { db } from "@/lib/db";
import { makeFamily, makeUser } from "@/lib/test/factories";
import { filesOnDisk, mediaFolder, sha } from "@/lib/test/files";

const canListen = await new Promise<boolean>((resolve) => {
  const probe = createServer();
  probe.once("error", () => resolve(false));
  probe.listen(0, "127.0.0.1", () => probe.close(() => resolve(true)));
});

let server: Server;
let media: ReturnType<typeof mediaFolder>;
let base: string;
let familyId: string;
let headers: Record<string, string>;

beforeAll(async () => {
  if (!canListen) return;
  migrate(db, { migrationsFolder: "./drizzle" });
  media = mediaFolder();
  const editorId = makeUser(db, { name: "Anna" }).id;
  familyId = makeFamily(db, editorId).id;
  headers = { authorization: `Bearer ${createToken(db, { userId: editorId, kind: "api" }, new Date()).token}` };
  await new Promise<void>((resolve) => {
    server = serve({ fetch: createApp({ db }).fetch, port: 0, hostname: "127.0.0.1" }, () => resolve()) as Server;
  });
  base = `http://127.0.0.1:${(server.address() as AddressInfo).port}/api/v1/families/${familyId}/knowledge/files`;
});

afterAll(() => {
  if (!canListen) return;
  server.closeAllConnections();
  server.close();
  media.clean();
});

it.skipIf(!canListen)("uploads and downloads megabytes", async () => {
  const content = randomBytes(8 * 1024 * 1024);
  const up = await fetch(`${base}/upload?name=big.bin&hash=${sha(content)}`, { method: "PUT", headers, body: new Uint8Array(content) });
  expect(up.status).toBe(201);
  const { item } = (await up.json()) as { item: { id: string; size: number } };
  expect(item.size).toBe(content.length);
  const down = await fetch(`${base}/items/${item.id}/content`, { headers });
  expect(down.headers.get("content-length")).toBe(String(content.length));
  expect(Buffer.from(await down.arrayBuffer()).equals(content)).toBe(true);
  const part = await fetch(`${base}/items/${item.id}/content`, { headers: { ...headers, range: "bytes=1000000-1000099" } });
  expect(part.status).toBe(206);
  expect(Buffer.from(await part.arrayBuffer()).equals(content.subarray(1_000_000, 1_000_100))).toBe(true);
  // A client that stops in the middle of a download doesn't hurt the next.
  const abort = new AbortController();
  const stopped = await fetch(`${base}/items/${item.id}/content`, { headers, signal: abort.signal });
  await stopped.body!.getReader().read();
  abort.abort();
  expect((await fetch(`${base}/items/${item.id}/content`, { headers })).status).toBe(200);
  expect((await fetch(`${base}/items/${item.id}/content`, { headers: { ...headers, "if-none-match": `"${sha(content)}"` } })).status).toBe(304);
});

it.skipIf(!canListen)("a client that goes away in the middle of an upload leaves no file", async () => {
  vi.spyOn(console, "error").mockImplementation(() => {});
  const before = filesOnDisk(media.dir, familyId);
  const temps = () => readdirSync(join(media.dir, "files", familyId, ".tmp"));
  const req = request(`${base}/upload?name=half.bin`, { method: "PUT", headers: { ...headers, "content-length": "5000000" } });
  req.on("error", () => {});
  req.write(randomBytes(100_000));
  await vi.waitFor(() => expect(temps()).toHaveLength(1), { timeout: 3000 });
  req.destroy();
  await vi.waitFor(() => expect(temps()).toEqual([]), { timeout: 3000 });
  expect(filesOnDisk(media.dir, familyId)).toEqual(before);
  const root = (await (await fetch(`${base}/items/root/children`, { headers })).json()) as { items: { name: string }[] };
  expect(root.items.map((i) => i.name)).toEqual(["big.bin"]);
});
