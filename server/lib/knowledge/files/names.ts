// Names of the family's files: what one may be, when two are the same, and the number a taken one
// gets. And the tags that stand for folders, which the files don't have (any more).

import { HttpError } from "@/lib/api/http";
import { MAX_PATH_LENGTH, MAX_TAGS, MAX_TAG_LENGTH, normalizePath } from "../input";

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

/** `name` itself when it is free, else the first free of "name 2", "name 3" … (before the
 *  extension). */
export function freeName(name: string, taken: (key: string) => boolean): string {
  if (!taken(nameKey(name))) return name;
  const extension = /(?<=.)\.[^.\s]{1,16}$/.exec(name)?.[0] ?? "";
  const stem = name.slice(0, name.length - extension.length);
  for (let n = 2; ; n++) {
    const tail = ` ${n}${extension}`;
    const candidate = `${cutBytes(stem, MAX_NAME_BYTES - bytes(tail)).trimEnd()}${tail}`;
    if (!taken(nameKey(candidate))) return candidate;
  }
}

/** `tags` and then the names of the folders a file was in (top first) as tags: a name the tags have
 *  already (case ignored) isn't added again, the spelling there stays. A name longer than a tag may
 *  be is cut; beyond MAX_TAGS the rest is left out. */
export function withFolderTags(tags: readonly string[], folders: readonly string[]): string[] {
  const out = [...tags];
  const seen = new Set(out.map(nameKey));
  for (const raw of folders) {
    let tag = "";
    for (const c of raw.normalize("NFC").trim()) {
      if (tag.length + c.length > MAX_TAG_LENGTH) break;
      tag += c;
    }
    tag = tag.trim();
    if (!tag || seen.has(nameKey(tag))) continue;
    if (out.length >= MAX_TAGS) break;
    seen.add(nameKey(tag));
    out.push(tag);
  }
  return out;
}
