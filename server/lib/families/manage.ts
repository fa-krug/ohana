import { randomUUID } from "node:crypto";
import { existsSync } from "node:fs";
import { asc, eq, sql } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { deletedFamilies, families, familyMembers, recipes, users } from "@/lib/db/schema";
import { AuthError } from "@/lib/auth/errors";
import { insertPresetTypes } from "@/lib/calendar/presets";
import { seedDefaultTags } from "@/lib/meals/recipes/tags";
import { insertDefaultCategories } from "@/lib/finance/presets";
import { pickMemberColor } from "./colors";
import { deleteFamilyPhotos } from "./photos";
import { FILES_DIR, deleteFamilyFiles } from "@/lib/knowledge/files/blobs";
import { SCAN_DIR, deleteFamilyScanFiles } from "@/lib/knowledge/scan-files";
import { deleteImageFile, resolveMediaPath } from "@/lib/meals/images/storage";
import { type Actor, type Role, isRole, requireRole } from "./roles";

export type Family = typeof families.$inferSelect;

export interface FamilyDto {
  id: string;
  name: string;
  role: Role;
  memberCount: number;
  /** The family's photo (the 512² square's path for /api/images/…), or null. */
  photo: string | null;
}

function cleanName(name: string): string {
  const trimmed = name.trim();
  if (!trimmed) throw new AuthError(400, "The family needs a name.");
  if (trimmed.length > 100) throw new AuthError(400, "The name is too long.");
  return trimmed;
}

/** Creates a family with the calendar's preset types for this year and the default finance
 *  categories (both named in `lang`); `editorId` (if given) becomes its first editor, with the
 *  palette's first color and the preset types. */
export function createFamily(
  db: Db,
  args: { name: string; editorId?: string; lang?: string },
  now: Date,
): Family {
  const name = cleanName(args.name);
  return db.transaction((tx) => {
    const family = tx
      .insert(families)
      .values({ id: randomUUID(), name, createdAt: now, updatedAt: now })
      .returning()
      .get();
    const lang = args.lang === "de" ? "de" : "en";
    if (args.editorId) {
      tx.insert(familyMembers)
        .values({ familyId: family.id, userId: args.editorId, role: "editor", color: pickMemberColor([]), joinedAt: now })
        .run();
      tx.update(users)
        .set({ lastFamilyId: family.id })
        .where(eq(users.id, args.editorId))
        .run();
    }
    insertPresetTypes(tx, family.id, lang, now.getUTCFullYear(), args.editorId ?? null);
    insertDefaultCategories(tx, family.id, lang);
    seedDefaultTags(tx as unknown as Db, family.id); // the meal tags every family starts with
    return family;
  });
}

export function getFamily(db: Db, familyId: string): Family {
  const family = db.select().from(families).where(eq(families.id, familyId)).get();
  if (!family) throw new AuthError(404, "Family not found.");
  return family;
}

export function listFamiliesOf(db: Pick<Db, "select">, userId: string): FamilyDto[] {
  const counts = db
    .select({ familyId: familyMembers.familyId, n: sql<number>`count(*)`.as("n") })
    .from(familyMembers)
    .groupBy(familyMembers.familyId)
    .as("counts");
  return db
    .select({
      id: families.id,
      name: families.name,
      role: familyMembers.role,
      memberCount: counts.n,
      photo: families.photo,
    })
    .from(familyMembers)
    .innerJoin(families, eq(families.id, familyMembers.familyId))
    .innerJoin(counts, eq(counts.familyId, families.id))
    .where(eq(familyMembers.userId, userId))
    .orderBy(asc(families.name))
    .all()
    .map((f) => ({ ...f, role: isRole(f.role) ? f.role : "viewer" }));
}

export function renameFamily(db: Db, actor: Actor, familyId: string, name: string, now: Date): void {
  requireRole(db, actor, familyId, "editor");
  getFamily(db, familyId);
  db.update(families)
    .set({ name: cleanName(name), updatedAt: now })
    .where(eq(families.id, familyId))
    .run();
}

/** Deletes a family with everything in it. Editors may only delete a family they are the
 *  sole member of; admins any family. */
export function deleteFamily(db: Db, actor: Actor, familyId: string): void {
  requireRole(db, actor, familyId, "editor");
  getFamily(db, familyId);
  if (!actor.admin) {
    const others = db
      .select({ userId: familyMembers.userId })
      .from(familyMembers)
      .where(eq(familyMembers.familyId, familyId))
      .all()
      .filter((m) => m.userId !== actor.id);
    if (others.length > 0) {
      throw new AuthError(400, "Remove the other members first, or ask an administrator.");
    }
  }
  db.transaction((tx) => dropFamily(tx, familyId), { behavior: "immediate" })(db);
}

/** Deletes a family's rows in the transaction `tx`; the function it gives deletes its files, to
 *  call once that is through (the worker finishes what it doesn't get to). */
export function dropFamily(tx: Pick<Db, "select" | "insert" | "delete">, familyId: string): (db: Db) => void {
  const images = tx.select({ image: recipes.image }).from(recipes).where(eq(recipes.familyId, familyId)).all();
  tx.delete(families).where(eq(families.id, familyId)).run(); // cascades members, people, invites
  tx.insert(deletedFamilies).values({ familyId, deletedAt: new Date() }).onConflictDoNothing().run();
  return (db) => {
    deleteFamilyFolders(db, familyId);
    for (const { image } of images) {
      try {
        deleteImageFile(image);
      } catch (e) {
        console.warn(`[families] could not delete the recipe photo ${image}:`, e);
      }
    }
  };
}

/** Deletes a deleted family's files under MEDIA_ROOT, and its mark once they are gone. */
function deleteFamilyFolders(db: Db, familyId: string): void {
  deleteFamilyPhotos(familyId);
  deleteFamilyScanFiles(familyId);
  deleteFamilyFiles(familyId);
  const left = ["members", SCAN_DIR, FILES_DIR].some((dir) => existsSync(resolveMediaPath(`${dir}/${familyId}`) ?? ""));
  if (!left) db.delete(deletedFamilies).where(eq(deletedFamilies.familyId, familyId)).run();
}

const RETRY_MS = 60 * 60 * 1000;
const tried = new WeakMap<Db, number>();

/** Maintenance: finishes deletions the server died in, or whose files couldn't be deleted (tried
 *  again every hour). */
export function finishFamilyDeletions(db: Db, now: Date): void {
  const due = db.select({ familyId: deletedFamilies.familyId }).from(deletedFamilies).all();
  const last = tried.get(db);
  if (!due.length || (last !== undefined && Math.abs(now.getTime() - last) < RETRY_MS)) return;
  tried.set(db, now.getTime());
  for (const { familyId } of due) {
    // One that is there again (an old database put back) keeps its files.
    const back = db.select({ id: families.id }).from(families).where(eq(families.id, familyId)).get();
    if (back) db.delete(deletedFamilies).where(eq(deletedFamilies.familyId, familyId)).run();
    else deleteFamilyFolders(db, familyId);
  }
}

/** The family "/" opens for the user: the last one opened, else the first by name. */
export function defaultFamilyId(db: Db, user: { id: string; lastFamilyId: string | null }): string | null {
  const mine = listFamiliesOf(db, user.id);
  if (user.lastFamilyId && mine.some((f) => f.id === user.lastFamilyId)) return user.lastFamilyId;
  return mine[0]?.id ?? null;
}

export function rememberFamily(db: Db, userId: string, familyId: string): void {
  db.update(users).set({ lastFamilyId: familyId }).where(eq(users.id, userId)).run();
}
