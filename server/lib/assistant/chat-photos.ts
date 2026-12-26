// The pictures the assistant works with (tools/photos.ts), kept with the chat in its folder under
// MEDIA_ROOT/assistant/ (page-images.ts, whose clean-up they share; never served, never backed up):
//   image_<id>.webp    a picture download_image got from the web, made upright and at most 2048×2048
//   before_<id>.json   what set_photo replaced: whose photo, its columns, the one it set, and
//   before_<id>_<n>.webp  copies of the replaced files, so undoing puts them back.
// The setters delete the files they replace, hence the copies. A photo goes back only while the
// one the call set is still there (409 else), under its old paths: so several changes of one photo
// can be undone one after the other, the last first. All of it is deleted after 30 days.

import { randomUUID } from "node:crypto";
import { existsSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { desc, eq } from "drizzle-orm";
import { HttpError } from "@/lib/api/http";
import { AuthError } from "@/lib/auth/errors";
import { AGENT_HOLD } from "@/lib/auth/token-scope";
import type { Db } from "@/lib/db";
import { chatItems } from "@/lib/db/schema";
import { type PhotoOwner, type PhotoRow, photoRow, restorePhotoRow, setPhoto } from "@/lib/families/photos";
import { requireRole } from "@/lib/families/roles";
import { resolveMediaPath, writeMediaFile } from "@/lib/meals/images/storage";
import { recipeImage, restoreRecipeImage, setRecipeImage } from "@/lib/meals/recipes/images";
import { chatDir } from "./page-images";

/** Pictures from the web a chat keeps at most. */
export const MAX_CHAT_IMAGES = 50;
const ID = /^[0-9a-f-]{36}$/;
const IMAGE = /^data:image\/[a-z]+;base64,(.+)$/;

/** The chat a picture belongs to, and who acts. */
export interface PhotoContext {
  db: Db;
  familyId: string;
  chatId: string;
  userId: string;
}

/** Whose photo is set: a recipe's, the family's, a member's or a person's. */
export type PhotoTarget = PhotoOwner | { kind: "recipe"; id: string };

interface Before {
  target: PhotoTarget;
  row: PhotoRow;
  /** The photo the call set: only that one is taken back. */
  set: string;
}

const fileOf = (at: PhotoContext, name: string) => `${chatDir(at.familyId, at.chatId)}/${name}`;

function read(rel: string | null): Buffer | null {
  const abs = rel ? resolveMediaPath(rel) : null;
  return abs && existsSync(abs) ? readFileSync(abs) : null;
}

// ---- Pictures to use ----

/** Throws when the chat keeps as many pictures as it may. */
export function checkRoom(at: PhotoContext): void {
  const dir = resolveMediaPath(chatDir(at.familyId, at.chatId));
  const kept = dir && existsSync(dir) ? readdirSync(dir).filter((n) => n.startsWith("image_")).length : 0;
  if (kept >= MAX_CHAT_IMAGES) throw new HttpError(409, `This chat has ${MAX_CHAT_IMAGES} pictures already: go on in a new one`);
}

/** Keeps a picture (a WebP) with the chat; its id. */
export function keepImage(at: PhotoContext, webp: Buffer): string {
  const id = randomUUID();
  writeMediaFile(fileOf(at, `image_${id}.webp`), webp);
  return id;
}

/** The picture `ref` names: the id download_image gave, or "attached[:n]", the nth picture of the
 *  newest message of the user that has any. */
export function imageOf(at: PhotoContext, ref: string): Buffer {
  const attached = /^attached(?::(\d+))?$/i.exec(ref);
  if (attached) return attachedImage(at, Number(attached[1] ?? 1));
  const found = ID.test(ref) ? read(fileOf(at, `image_${ref}.webp`)) : null;
  if (!found) throw new HttpError(404, 'No such picture in this chat: give the id download_image returned, or "attached"');
  return found;
}

function attachedImage(at: PhotoContext, n: number): Buffer {
  const rows = at.db.select({ item: chatItems.item }).from(chatItems).where(eq(chatItems.chatId, at.chatId)).orderBy(desc(chatItems.seq)).all();
  for (const row of rows) {
    const item = JSON.parse(row.item) as { kind: string; attachments?: { kind: string; url?: string }[] };
    if (item.kind !== "user") continue;
    const images = (item.attachments ?? []).filter((a) => a.kind === "image");
    if (!images.length) continue;
    const data = IMAGE.exec(images[n - 1]?.url ?? "")?.[1];
    if (!data) throw new HttpError(404, `The user's message has ${images.length} attached ${images.length === 1 ? "picture" : "pictures"}`);
    return Buffer.from(data, "base64");
  }
  throw new HttpError(404, "The user attached no picture to this chat");
}

// ---- Setting a photo, and putting the one before back ----

/** The photo of `target` now, for someone who may change it. */
function rowOf(at: PhotoContext, target: PhotoTarget): PhotoRow {
  if (target.kind !== "recipe") return photoRow(at.db, { id: at.userId }, at.familyId, target);
  requireRole(at.db, { id: at.userId }, at.familyId, "editor");
  return { photo: recipeImage(at.db, at.familyId, target.id) || null, photoOriginal: null, photoCrop: null };
}

const PATHS = ["photo", "photoOriginal"] as const;

/** Sets the photo of `target`; the id that undoes it (`undoPhoto`). */
export async function replacePhoto(at: PhotoContext, target: PhotoTarget, image: Buffer, now: Date): Promise<string> {
  const row = rowOf(at, target);
  const copies = PATHS.map((key) => read(row[key]));
  // A file that is gone can't come back: without the square there is no photo, without the
  // original only the square.
  const before: PhotoRow = !copies[0]
    ? { photo: null, photoOriginal: null, photoCrop: null }
    : { photo: row.photo, photoOriginal: copies[1] ? row.photoOriginal : null, photoCrop: copies[1] ? row.photoCrop : null };
  // The copies first: setting deletes the files, and nothing is lost if the disk is full.
  const id = randomUUID();
  PATHS.forEach((key, i) => {
    if (before[key]) writeMediaFile(fileOf(at, `before_${id}_${i}.webp`), copies[i]!);
  });
  if (target.kind === "recipe") await setRecipeImage(at.db, at.familyId, target.id, image, now);
  else await setPhoto(at.db, { id: at.userId }, at.familyId, target, image, now);
  const kept: Before = { target, row: before, set: rowOf(at, target).photo ?? "" };
  writeMediaFile(fileOf(at, `before_${id}.json`), Buffer.from(JSON.stringify(kept)));
  return id;
}

/** Puts the photo back that the change `id` replaced (or none, if there was none). `agent`: asked
 *  for with an agent token, which changes no members. */
export function undoPhoto(at: PhotoContext, id: string, now: Date, agent = false): void {
  const json = ID.test(id) ? read(fileOf(at, `before_${id}.json`)) : null;
  if (!json) throw new HttpError(404, "The photo before is no longer kept");
  const { target, row, set } = JSON.parse(json.toString()) as Before;
  if (agent && (target.kind === "member" || target.kind === "person")) throw new AuthError(403, AGENT_HOLD);
  if ((rowOf(at, target).photo ?? "") !== set) throw new HttpError(409, "The photo was changed again since");
  PATHS.forEach((key, i) => {
    const rel = row[key];
    if (!rel) return;
    const copy = read(fileOf(at, `before_${id}_${i}.webp`));
    if (!copy) throw new HttpError(404, "The photo before is no longer kept");
    writeMediaFile(rel, copy);
  });
  if (target.kind === "recipe") restoreRecipeImage(at.db, at.familyId, target.id, row.photo ?? "", now);
  else restorePhotoRow(at.db, { id: at.userId }, at.familyId, target, row);
  for (const name of [`before_${id}.json`, `before_${id}_0.webp`, `before_${id}_1.webp`]) {
    rmSync(resolveMediaPath(fileOf(at, name))!, { force: true });
  }
}
