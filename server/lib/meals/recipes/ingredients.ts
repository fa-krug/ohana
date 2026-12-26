// The shared ingredients: an internal list, so that the same ingredient of several recipes adds up on
// the shopping list. Nobody edits it; a name it doesn't have yet joins it when a recipe is saved.
import { eq } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { ingredients, recipeIngredients } from "@/lib/db/schema";
import { SEED_INGREDIENTS } from "./seed-data";

type Names = { nameEn: string; nameDe: string };

/** Names that mean something else in the other language ("paprika" is a spice in English). */
const FALSE_FRIENDS = new Set(["paprika"]);

const clean = (name: string) => name.normalize("NFC").trim().replace(/\s+/g, " ");
/** In JS: SQLite's lower() leaves "Ö" alone. */
const fold = (name: string) => clean(name).toLowerCase();

/** Both names are the same, and (typed in the app, which sends one name for both) whichever language
 *  it is, `other` has it. */
function isTypedNameOf(typed: Names, other: Names): boolean {
  const name = fold(typed.nameEn);
  if (name !== fold(typed.nameDe) || FALSE_FRIENDS.has(name)) return false;
  return name === fold(other.nameEn) || name === fold(other.nameDe);
}

const sameNames = (a: Names, b: Names) => fold(a.nameEn) === fold(b.nameEn) && fold(a.nameDe) === fold(b.nameDe);

export function createIngredient(
  db: Db,
  input: { nameEn: string; nameDe: string; category?: string },
): { id: number } {
  const row = db
    .insert(ingredients)
    .values({ nameEn: clean(input.nameEn), nameDe: clean(input.nameDe), category: input.category ?? "OTHER" })
    .returning({ id: ingredients.id })
    .get();
  return { id: row.id };
}

export function findOrCreateIngredient(
  db: Db,
  input: { nameEn: string; nameDe: string; category?: string },
): { id: number } {
  const all = db.select().from(ingredients).orderBy(ingredients.id).all();
  const existing =
    all.find((i) => sameNames(input, i)) ??
    all.find((i) => fold(i.nameEn) === fold(input.nameEn)) ??
    all.find((i) => isTypedNameOf(input, i));
  return existing ? { id: existing.id } : createIngredient(db, input);
}

/** Merges ingredients that are in the list twice: the same names, or a typed name ("Salz" for both
 *  languages) of an ingredient there is ("salt" / "Salz"). The recipes keep their rows, which then name the
 *  one that stays: a seeded one, else one with two names, else the oldest. Two whose names differ in
 *  one language stay two ("cream" and "heavy cream" are both "Sahne"). Runs at every server start. */
export function mergeDuplicateIngredients(db: Db): { from: string; into: string }[] {
  return db.transaction(
    (tx) => {
      const seeded = new Set(SEED_INGREDIENTS.map((s) => `${s.nameEn}/${s.nameDe}`));
      const rank = (i: Names) =>
        seeded.has(`${i.nameEn}/${i.nameDe}`) ? 0 : fold(i.nameEn) !== fold(i.nameDe) ? 1 : 2;
      const all = tx.select().from(ingredients).all().sort((a, b) => rank(a) - rank(b) || a.id - b.id);
      const kept: typeof all = [];
      const merged: { from: string; into: string }[] = [];
      for (const item of all) {
        const target =
          kept.find((k) => sameNames(item, k)) ??
          (rank(item) > 0 ? kept.find((k) => isTypedNameOf(item, k)) : undefined);
        if (!target) {
          kept.push(item);
          continue;
        }
        if (target.category === "OTHER" && item.category !== "OTHER") {
          target.category = item.category;
          tx.update(ingredients).set({ category: item.category }).where(eq(ingredients.id, target.id)).run();
        }
        // First the recipes' rows: they would go with the ingredient (ON DELETE CASCADE).
        tx.update(recipeIngredients).set({ ingredientId: target.id }).where(eq(recipeIngredients.ingredientId, item.id)).run();
        tx.delete(ingredients).where(eq(ingredients.id, item.id)).run();
        merged.push({ from: `${item.nameEn} / ${item.nameDe}`, into: `${target.nameEn} / ${target.nameDe}` });
      }
      return merged;
    },
    { behavior: "immediate" },
  );
}
