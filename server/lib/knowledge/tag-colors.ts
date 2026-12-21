// The colors of the family's tags: Finder's palette, so Finder and Files show a tag in the family's
// color (FileItem `tagColors`, the app's tags list). Kept on the family's list (`kb_tags.color`), by
// the tag's name case ignored; a used tag given a color gets an entry for it. Setting one changes
// every file carrying the tag for the devices (bumpNodes), so Finder hears of it.

import { randomUUID } from "node:crypto";
import { and, eq, sql } from "drizzle-orm";
import { HttpError } from "@/lib/api/http";
import type { Db } from "@/lib/db";
import { kbNodes, kbTags } from "@/lib/db/schema";
import { listTags } from "./documents";
import { bumpNodes, type FilesTx } from "./files/changes";

/** Finder's colors, in its order (1–7 in a tag's `_kMDItemUserTags` entry). */
export const TAG_COLORS = ["gray", "green", "purple", "blue", "yellow", "red", "orange"] as const;
export type TagColor = (typeof TAG_COLORS)[number];

export const isTagColor = (v: unknown): v is TagColor => typeof v === "string" && (TAG_COLORS as readonly string[]).includes(v);

/** A color as given (null: none). */
export function cleanTagColor(v: unknown, field = "color"): TagColor | null {
  if (v === null) return null;
  if (!isTagColor(v)) throw new HttpError(400, `${field} must be one of ${TAG_COLORS.join(", ")} or null`);
  return v;
}

/** The family's colored tags: lowercase name → color. */
export function tagColorsOf(db: Pick<Db, "select">, familyId: string): Map<string, TagColor> {
  const rows = db
    .select({ key: kbTags.nameKey, color: kbTags.color })
    .from(kbTags)
    .where(and(eq(kbTags.familyId, familyId), sql`${kbTags.color} is not null`))
    .all();
  return new Map(rows.filter((r) => isTagColor(r.color)).map((r) => [r.key, r.color as TagColor]));
}

/** `tags`' colors, those that have one: tag → color. */
export function colorsFor(colors: Map<string, TagColor>, tags: readonly string[]): Record<string, TagColor> {
  const out: Record<string, TagColor> = {};
  for (const tag of tags) {
    const color = colors.get(tag.toLowerCase());
    if (color) out[tag] = color;
  }
  return out;
}

/** The family's files carrying `key` (lowercase), the trash too, changed for the devices. */
export function bumpTagged(tx: FilesTx, familyId: string, key: string, now: Date): void {
  const ids = tx
    .select({ id: kbNodes.id })
    .from(kbNodes)
    .where(and(eq(kbNodes.familyId, familyId), sql`exists (select 1 from json_each(${kbNodes.tags}) t where lower(t.value) = ${key})`))
    .orderBy(kbNodes.id)
    .all()
    .map((r) => r.id);
  bumpNodes(tx, familyId, ids, now);
}

/** Writes the color of `key`'s entry (made, named `name`, when there's none). */
function writeColor(tx: FilesTx, familyId: string, name: string, color: TagColor | null, now: Date): void {
  const key = name.toLowerCase();
  const entry = tx.select().from(kbTags).where(and(eq(kbTags.familyId, familyId), eq(kbTags.nameKey, key))).get();
  if (entry) tx.update(kbTags).set({ color }).where(eq(kbTags.id, entry.id)).run();
  else if (color) tx.insert(kbTags).values({ id: randomUUID(), familyId, name, nameKey: key, color, createdAt: now }).run();
  bumpTagged(tx, familyId, key, now);
}

/** Sets `tag`'s color (null: none), which the family has (on a file or its list, case ignored; else
 *  404). `before`: its color until now (the undo). */
export function setTagColor(db: Db, familyId: string, tag: string, color: TagColor | null, now: Date): { before: TagColor | null } {
  return db.transaction(
    (tx) => {
      const key = tag.toLowerCase();
      const known = listTags(tx, familyId).find((t) => t.tag.toLowerCase() === key);
      if (!known) throw new HttpError(404, "The family has no such tag");
      const before = tagColorsOf(tx, familyId).get(key) ?? null;
      if (before !== color) writeColor(tx, familyId, known.tag, color, now);
      return { before };
    },
    { behavior: "immediate" },
  );
}

/** Colors Finder gave tags of a file (PATCH / upload `tagColors`): taken for those of `tags` (the
 *  file's tags then) that have no color yet; the family's color wins over Finder's. */
export function adoptTagColors(db: Db, familyId: string, given: Record<string, TagColor>, tags: readonly string[], now: Date): void {
  const wanted = tags.filter((t) => given[t]);
  if (!wanted.length) return;
  db.transaction(
    (tx) => {
      const colors = tagColorsOf(tx, familyId);
      const done = new Set<string>();
      for (const tag of wanted) {
        const key = tag.toLowerCase();
        if (colors.has(key) || done.has(key)) continue;
        done.add(key);
        writeColor(tx, familyId, tag, given[tag], now);
      }
    },
    { behavior: "immediate" },
  );
}

/** `tagColors` as sent: {tag: color}, unknown colors left out (a device may know more than we do). */
export function cleanTagColors(v: unknown, field = "tagColors"): Record<string, TagColor> {
  if (v === undefined || v === null) return {};
  if (typeof v !== "object" || Array.isArray(v)) throw new HttpError(400, `${field} must be an object`);
  const out: Record<string, TagColor> = {};
  for (const [tag, color] of Object.entries(v as Record<string, unknown>).slice(0, 200)) {
    if (isTagColor(color)) out[tag.normalize("NFC").trim()] = color;
  }
  return out;
}
