// Contents on the disk that the database doesn't know: after a database was put back (a copy from the
// bucket, or the night's), these are the files added since. Their names are lost with the rows, the
// bytes aren't: each becomes a file again, in a folder "Recovered" at the top of its family's files,
// so that nobody loses it unseen when the cleanup deletes what nothing needs (after 30 days).

import { closeSync, openSync, readSync, readdirSync, statSync } from "node:fs";
import { join } from "node:path";
import { isNotNull } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { backupObjects, families } from "@/lib/db/schema";
import { FILES_DIR, isNeeded } from "./blobs";
import { addEntry, knownDocument } from "./entries";
import { freeName, joinPath, nameKey } from "./names";
import { insertNode, nameIn } from "./store";
import { childByKey, pathOf, rootOf } from "./tree";

export const RECOVERED_FOLDER = "Recovered";
const HASH_RE = /^[0-9a-f]{64}$/;
/** How much of a file's start and end is looked at: a zip file names what is in it there. */
const PEEK_BYTES = 64 * 1024;

const ZIPPED: [string, string][] = [
  ["word/", ".docx"],
  ["xl/", ".xlsx"],
  ["ppt/", ".pptx"],
  ["opendocument.text", ".odt"],
  ["opendocument.spreadsheet", ".ods"],
  ["opendocument.presentation", ".odp"],
  ["application/epub+zip", ".epub"],
];

/** The extension a file's first bytes suggest: ".txt" for readable UTF-8, ".bin" when they say nothing. */
export function guessExtension(path: string): string {
  const { size } = statSync(path);
  const fd = openSync(path, "r");
  try {
    const peek = (at: number) => {
      const bytes = Buffer.alloc(Math.min(PEEK_BYTES, size - at));
      readSync(fd, bytes, 0, bytes.length, at);
      return bytes.toString("latin1");
    };
    const start = peek(0);
    if (start.startsWith("%PDF-")) return ".pdf";
    if (start.startsWith("\xff\xd8\xff")) return ".jpg";
    if (start.startsWith("\x89PNG\r\n\x1a\n")) return ".png";
    if (start.slice(4, 8) === "ftyp" && /^(hei[cxms]|hev[cx]|mif1|msf1)/.test(start.slice(8, 12))) return ".heic";
    if (start.startsWith("PK\x03\x04")) {
      const names = start + peek(Math.max(0, size - PEEK_BYTES));
      return ZIPPED.find(([name]) => names.includes(name))?.[1] ?? ".zip";
    }
    return isText(start, size > PEEK_BYTES) ? ".txt" : ".bin";
  } finally {
    closeSync(fd);
  }
}

/** Whether bytes (as latin1) read as UTF-8 text; `more`: they are only the start of a file. */
function isText(start: string, more: boolean): boolean {
  if (!start) return false;
  try {
    const text = new TextDecoder("utf-8", { fatal: true }).decode(Buffer.from(start, "latin1"), { stream: more });
    return !/[\0-\x08\x0b\x0e-\x1f\x7f]/.test(text);
  } catch {
    return false;
  }
}

const names = (dir: string): string[] => {
  try {
    return readdirSync(dir);
  } catch {
    return [];
  }
};

/**
 * Makes files of the contents under `mediaRoot` the database doesn't know (marked *New*). Left out:
 * those the backup knew to be deleted here (`backup_objects.gone_since`). `unknown`: the paths of
 * contents whose family the database doesn't know at all; they stay as they are.
 */
export function recoverContents(db: Db, mediaRoot: string, now: Date): { recovered: number; unknown: string[] } {
  const deleted = new Set(db.select({ path: backupObjects.path }).from(backupObjects).where(isNotNull(backupObjects.goneSince)).all().map((r) => r.path));
  const known = new Set(db.select({ id: families.id }).from(families).all().map((f) => f.id));
  const unknown: string[] = [];
  let recovered = 0;
  for (const familyId of names(join(mediaRoot, FILES_DIR)).filter((n) => !n.startsWith("."))) {
    const found: { hash: string; path: string }[] = [];
    for (const part of names(join(mediaRoot, FILES_DIR, familyId)).filter((n) => /^[0-9a-f]{2}$/.test(n))) {
      for (const hash of names(join(mediaRoot, FILES_DIR, familyId, part)).filter((n) => HASH_RE.test(n))) {
        const path = `${FILES_DIR}/${familyId}/${part}/${hash}`;
        if (!known.has(familyId)) unknown.push(path);
        else if (!deleted.has(path) && !isNeeded(db, familyId, hash)) found.push({ hash, path: join(mediaRoot, path) });
      }
    }
    if (found.length) recovered += addRecovered(db, familyId, found, now);
  }
  return { recovered, unknown };
}

function addRecovered(db: Db, familyId: string, found: { hash: string; path: string }[], now: Date): number {
  return db.transaction(
    (tx) => {
      const missing = found.filter((f) => !isNeeded(tx, familyId, f.hash));
      if (!missing.length) return 0;
      const root = rootOf(tx, familyId);
      const there = childByKey(tx, root.id, nameKey(RECOVERED_FOLDER));
      const folder =
        there?.kind === "folder"
          ? there
          : insertNode(tx, familyId, root.id, { kind: "folder", name: nameIn(tx, root.id, RECOVERED_FOLDER, "folder", { rename: true }) }, null, now);
      for (const { hash, path } of missing) {
        const { size, mtimeMs } = statSync(path);
        const name = freeName(`${hash.slice(0, 12)}${guessExtension(path)}`, "file", (key) => childByKey(tx, folder.id, key) !== null);
        const file = { hash, size, mtime: Math.floor(mtimeMs), tags: [] };
        const node = insertNode(tx, familyId, folder.id, { kind: "file", name, ...file, importedAt: now }, null, now);
        const at = joinPath(pathOf(tx, folder), name);
        addEntry(tx, node, { ...file, path: at }, knownDocument(tx, familyId, hash, at), null, now);
      }
      return missing.length;
    },
    { behavior: "immediate" },
  );
}
