// Names of the family's files and folders: what one may be, when two are the same, and the number
// a taken one gets.

import { HttpError } from "@/lib/api/http";
import { MAX_PATH_LENGTH, normalizePath } from "../input";

/** Bytes of a name (UTF-8), as file systems have it. */
export const MAX_NAME_BYTES = 255;

const bytes = (s: string) => Buffer.byteLength(s, "utf8");

/** One part of a path: NFC, no "/", no control characters, not hidden (".…", as the paths of the
 *  documents), not blank, at most MAX_NAME_BYTES. Spaces around it are kept: Finder has them too. */
export function cleanNodeName(v: unknown, field = "name"): string {
  const name = normalizePath(v);
  if (name === null || name.includes("/") || !name.trim()) throw new HttpError(400, `${field} must be a file name (not hidden, without slashes)`);
  if (bytes(name) > MAX_NAME_BYTES) throw new HttpError(400, `${field} is too long (max. ${MAX_NAME_BYTES} bytes)`);
  return name;
}

/** What makes two names the same: Macs ignore case. */
export function nameKey(name: string): string {
  return name.normalize("NFC").toLowerCase().replace(/ς/g, "σ").normalize("NFC");
}

export function joinPath(parent: string, name: string): string {
  return parent ? `${parent}/${name}` : name;
}

/** 400 for a path longer than the documents' may be. */
export function checkPathLength(path: string): void {
  if (path.length > MAX_PATH_LENGTH) throw new HttpError(400, `The path is too long (max. ${MAX_PATH_LENGTH} characters)`);
}

/** The first `count` characters' worth of bytes, never inside a character. */
function cutBytes(s: string, max: number): string {
  let out = "";
  let size = 0;
  for (const c of s) {
    size += bytes(c);
    if (size > max) break;
    out += c;
  }
  return out;
}

/** `name` itself when it is free, else the first free of "name 2", "name 3" … (before a file's
 *  extension). */
export function freeName(name: string, kind: "folder" | "file", taken: (key: string) => boolean): string {
  if (!taken(nameKey(name))) return name;
  const extension = kind === "file" ? (/(?<=.)\.[^.\s]{1,16}$/.exec(name)?.[0] ?? "") : "";
  const stem = name.slice(0, name.length - extension.length);
  for (let n = 2; ; n++) {
    const tail = ` ${n}${extension}`;
    const candidate = `${cutBytes(stem, MAX_NAME_BYTES - bytes(tail)).trimEnd()}${tail}`;
    if (!taken(nameKey(candidate))) return candidate;
  }
}
