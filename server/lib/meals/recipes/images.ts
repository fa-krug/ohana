import { and, eq } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { recipes } from "@/lib/db/schema";
import { AuthError } from "@/lib/auth/errors";
import { processToWebp, writeRecipeImage, deleteImageFile } from "@/lib/meals/images/storage";

function ownedRecipe(db: Db, familyId: string, recipeId: string): { image: string } {
  const row = db
    .select({ image: recipes.image })
    .from(recipes)
    .where(and(eq(recipes.id, recipeId), eq(recipes.familyId, familyId)))
    .get();
  if (!row) throw new AuthError(404, "Recipe not found");
  return row;
}

export async function setRecipeImage(
  db: Db,
  familyId: string,
  recipeId: string,
  input: Buffer,
  now: Date,
): Promise<void> {
  const { image: old } = ownedRecipe(db, familyId, recipeId);
  const webp = await processToWebp(input);
  const rel = writeRecipeImage(recipeId, webp, now);
  if (old) deleteImageFile(old);
  db.update(recipes).set({ image: rel, updatedAt: now }).where(eq(recipes.id, recipeId)).run();
}

export function removeRecipeImage(db: Db, familyId: string, recipeId: string): void {
  const { image } = ownedRecipe(db, familyId, recipeId);
  if (image) deleteImageFile(image);
  db.update(recipes).set({ image: "" }).where(eq(recipes.id, recipeId)).run();
}

/** The path of a recipe's photo ("" for none); 404 for another family's recipe. */
export function recipeImage(db: Db, familyId: string, recipeId: string): string {
  return ownedRecipe(db, familyId, recipeId).image;
}

/** Puts an earlier photo back (its file is there again; "": none) and deletes the one now. */
export function restoreRecipeImage(db: Db, familyId: string, recipeId: string, image: string, now: Date): void {
  const { image: current } = ownedRecipe(db, familyId, recipeId);
  db.update(recipes).set({ image, updatedAt: now }).where(eq(recipes.id, recipeId)).run();
  if (current && current !== image) deleteImageFile(current);
}
