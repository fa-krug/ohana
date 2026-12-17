// The family's files on the server under test: a media folder of its own and the routes called with
// bytes or JSON.

import { createHash } from "node:crypto";
import { existsSync, mkdtempSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { handleDisabledModules } from "@/lib/api/disabled-modules";
import { createFamilyApi } from "@/lib/api/family-api";
import { createToken } from "@/lib/auth/tokens";
import type { Db } from "@/lib/db";
import { handleFamilyApp } from "@/lib/families/app-routes";
import { handleKnowledge } from "@/lib/knowledge/routes";
import { NOW } from "./factories";

export const sha = (s: string | Buffer) => createHash("sha256").update(s).digest("hex");

/** A media folder for one test; `clean` at its end. */
export function mediaFolder(): { dir: string; clean: () => void } {
  const before = process.env.MEDIA_ROOT;
  const dir = mkdtempSync(join(tmpdir(), "ohana-files-"));
  process.env.MEDIA_ROOT = dir;
  return {
    dir,
    clean: () => {
      rmSync(dir, { recursive: true, force: true });
      if (before === undefined) delete process.env.MEDIA_ROOT;
      else process.env.MEDIA_ROOT = before;
    },
  };
}

/** The files below MEDIA_ROOT/files/<familyId>: blobs by hash, and how many temporary ones. */
export function filesOnDisk(dir: string, familyId: string): { blobs: string[]; temps: number } {
  const root = join(dir, "files", familyId);
  const all = existsSync(root) ? readdirSync(root, { recursive: true, withFileTypes: true }).filter((f) => f.isFile()).map((f) => f.name) : [];
  return { blobs: all.filter((n) => /^[0-9a-f]{64}$/.test(n)).sort(), temps: all.filter((n) => n.endsWith(".part")).length };
}

// eslint-disable-next-line @typescript-eslint/no-explicit-any
export type FilesRes = { status: number; data: any; headers: Headers; bytes: Buffer };

/** Calls below /families/{familyId} as `userId`; a string, Buffer or stream is sent as it is. */
export function filesCaller(db: Db, familyId: string, userId: string, now: () => Date = () => NOW) {
  const handler = createFamilyApi([handleDisabledModules, handleFamilyApp, handleKnowledge], { db, appUrl: "http://ohana.test", now });
  const token = createToken(db, { userId, kind: "api" }, NOW).token;
  return async (method: string, path: string, body?: unknown, headers: Record<string, string> = {}): Promise<FilesRes> => {
    const raw = typeof body === "string" || body instanceof Uint8Array || body instanceof ReadableStream;
    const res = await handler(
      new Request(`http://ohana.test/api/v1/families/${familyId}${path}`, {
        method,
        headers: { authorization: `Bearer ${token}`, ...(body !== undefined && !raw ? { "content-type": "application/json" } : {}), ...headers },
        body: body === undefined ? undefined : ((raw ? body : JSON.stringify(body)) as BodyInit),
        duplex: "half",
      } as RequestInit),
    );
    const bytes = Buffer.from(await res.arrayBuffer());
    let data = null;
    if (res.headers.get("content-type")?.startsWith("application/json")) data = JSON.parse(bytes.toString("utf8"));
    return { status: res.status, data, headers: res.headers, bytes };
  };
}
