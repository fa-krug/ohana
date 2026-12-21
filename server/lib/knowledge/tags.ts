// The family's tags as a whole (Settings → Knowledge's tags, the assistant's add_tag, rename_tag and
// remove_tag): a tag added to the family's list before any file has it (`kb_tags`), and a tag
// renamed or removed on every file on the server, the trash too, taking its entry on the list
// along. The routes (routes.ts) and the assistant (tools/knowledge-files.ts) both go through here,
// so they check and do the same. Documents of linked folders keep their tags: those are the
// device's Finder tags.

import { randomUUID } from "node:crypto";
import { and, eq } from "drizzle-orm";
import { HttpError } from "@/lib/api/http";
import type { Db } from "@/lib/db";
import { kbTags } from "@/lib/db/schema";
import { countLinkedWithTag, listTags } from "./documents";
import { retagNodes } from "./files/store";
import { cleanTags } from "./input";
import { bumpTagged, tagColorsOf } from "./tag-colors";

/** A tag as the files carry it, to rename or remove: exactly (NFC), not tidied. */
export function existingTag(v: unknown, field: string): string {
  if (typeof v !== "string" || !v) throw new HttpError(400, `${field} must be a tag`);
  return v.normalize("NFC");
}

/** A tag to add or rename to, tidied like a file's tags (trimmed, NFC, at most 100 characters). */
export function newTag(v: unknown, field: string): string {
  if (typeof v !== "string") throw new HttpError(400, `${field} must be a tag`);
  const [tag] = cleanTags([v], field);
  if (!tag) throw new HttpError(400, `${field} must be a tag`);
  return tag;
}

const entryOf = (db: Db, familyId: string, key: string) =>
  db.select().from(kbTags).where(and(eq(kbTags.familyId, familyId), eq(kbTags.nameKey, key))).get();

/** Adds `tag` to the family's list, unless the family has it already (on its list or on a
 *  document, case ignored). `added`: whether it was new. */
export function addFamilyTag(db: Db, familyId: string, tag: string, now: Date): { added: boolean } {
  return db.transaction(
    (tx) => {
      const key = tag.toLowerCase();
      const has = listTags(tx, familyId).some((t) => t.tag.toLowerCase() === key) || entryOf(tx as unknown as Db, familyId, key);
      if (has) return { added: false };
      tx.insert(kbTags).values({ id: randomUUID(), familyId, name: tag, nameKey: key, createdAt: now }).run();
      return { added: true };
    },
    { behavior: "immediate" },
  );
}

/** What a rename or removal on every file did. */
export interface Retagged {
  /** The files changed, each with its tags before. */
  files: { id: string; tags: string[] }[];
  /** The entry on the family's list it took away (renamed, merged or removed), as it was spelled;
   *  null: none. */
  unlisted: string | null;
  /** That entry's color (null: none). */
  unlistedColor: string | null;
  /** Documents of linked folders (listed) that still carry `from`: only their device changes them. */
  kept: number;
}

/** `from` renamed to `to` (null: removed) on every file on the server carrying exactly it, the
 *  trash too (retagNodes), and on the family's list: its entry (case ignored) is renamed, or deleted
 *  when `to` is there already or the tag goes. All in one transaction. */
export function retagFamily(db: Db, familyId: string, from: string, to: string | null, now: Date): Retagged {
  return db.transaction(
    (tx) => {
      const tdb = tx as unknown as Db;
      if (to === from) return { files: [], unlisted: null, unlistedColor: null, kept: countLinkedWithTag(tx, familyId, from) };
      const toColor = () => (to === null ? null : (tagColorsOf(tdb, familyId).get(to.toLowerCase()) ?? null));
      const colorBefore = toColor();
      const files = retagNodes(tdb, familyId, from, to, now);
      const entry = entryOf(tdb, familyId, from.toLowerCase());
      let unlisted: string | null = null;
      let unlistedColor: string | null = null;
      if (entry) {
        const key = to?.toLowerCase();
        const target = to !== null && key !== entry.nameKey ? entryOf(tdb, familyId, key!) : undefined;
        if (to === null || target) {
          // Merged: the tag it goes into keeps its color, or takes this one's.
          if (target && !target.color && entry.color) tx.update(kbTags).set({ color: entry.color }).where(eq(kbTags.id, target.id)).run();
          tx.delete(kbTags).where(eq(kbTags.id, entry.id)).run();
          unlisted = entry.name;
        } else if (entry.name !== to) {
          tx.update(kbTags).set({ name: to, nameKey: key! }).where(eq(kbTags.id, entry.id)).run();
          unlisted = entry.name;
        }
        if (unlisted) unlistedColor = entry.color;
      }
      // Files that had `to` already and now show the color `from` brought along.
      if (to !== null && toColor() !== colorBefore) bumpTagged(tdb, familyId, to.toLowerCase(), now);
      return { files, unlisted, unlistedColor, kept: countLinkedWithTag(tx, familyId, from) };
    },
    { behavior: "immediate" },
  );
}
