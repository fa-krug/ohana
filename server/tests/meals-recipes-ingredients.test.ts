import { describe, expect, it } from "vitest";
import { eq } from "drizzle-orm";
import { createTestDb } from "@/lib/test/db";
import { families, ingredients, recipeIngredients, recipes, units } from "@/lib/db/schema";
import { createIngredient, findOrCreateIngredient, mergeDuplicateIngredients } from "@/lib/meals/recipes/ingredients";
import { seed } from "@/lib/meals/seed";

describe("createIngredient", () => {
  it("creates a global ingredient and returns its id", () => {
    const db = createTestDb();
    const { id } = createIngredient(db, { nameEn: "Saffron", nameDe: "Safran", category: "PANTRY" });
    const row = db.select().from(ingredients).where(eq(ingredients.id, id)).get();
    expect(row?.nameEn).toBe("Saffron");
    expect(row?.category).toBe("PANTRY");
  });
  it("defaults category to OTHER", () => {
    const db = createTestDb();
    const { id } = createIngredient(db, { nameEn: "Mystery", nameDe: "Mysterium" });
    expect(db.select().from(ingredients).where(eq(ingredients.id, id)).get()?.category).toBe("OTHER");
  });
});

describe("findOrCreateIngredient", () => {
  it("reuses an existing ingredient matched case-insensitively", () => {
    const db = createTestDb();
    const first = findOrCreateIngredient(db, { nameEn: "Basil", nameDe: "Basilikum" });
    const again = findOrCreateIngredient(db, { nameEn: "basil", nameDe: "Basilikum" });
    expect(again.id).toBe(first.id);
  });

  it("creates a new ingredient when the name is unknown", () => {
    const db = createTestDb();
    const a = findOrCreateIngredient(db, { nameEn: "Basil", nameDe: "Basilikum" });
    const b = findOrCreateIngredient(db, { nameEn: "Thyme", nameDe: "Thymian" });
    expect(b.id).not.toBe(a.id);
  });

  it("finds a name typed in either language, with spaces and umlauts", () => {
    const db = createTestDb();
    const salt = createIngredient(db, { nameEn: "salt", nameDe: "Salz" });
    const oil = createIngredient(db, { nameEn: "oil", nameDe: "Öl" });
    expect(findOrCreateIngredient(db, { nameEn: "Salz ", nameDe: "Salz " }).id).toBe(salt.id);
    expect(findOrCreateIngredient(db, { nameEn: "Salt", nameDe: "Salt" }).id).toBe(salt.id);
    expect(findOrCreateIngredient(db, { nameEn: "öl", nameDe: "öl" }).id).toBe(oil.id);
  });

  it("doesn't take a word for what it means in the other language", () => {
    const db = createTestDb();
    const pepper = createIngredient(db, { nameEn: "bell pepper", nameDe: "Paprika" });
    expect(findOrCreateIngredient(db, { nameEn: "paprika", nameDe: "paprika" }).id).not.toBe(pepper.id);
  });
});

describe("mergeDuplicateIngredients", () => {
  const now = new Date("2026-06-27T12:00:00Z");

  it("keeps every recipe's rows and names the ingredient that stays", () => {
    const db = createTestDb();
    db.insert(families).values({ id: "h1", name: "Home", createdAt: now, updatedAt: now }).run();
    seed(db);
    const gram = db.select().from(units).where(eq(units.abbreviation, "g")).get()!.id;
    const salt = db.select().from(ingredients).where(eq(ingredients.nameEn, "salt")).get()!.id;
    // As the app stored them: rows of its own for a name the list has.
    const insert = (nameEn: string, nameDe: string, category = "OTHER") =>
      db.insert(ingredients).values({ nameEn, nameDe, category }).returning().get().id;
    const typed = insert("Salz", "Salz");
    const again = insert("salz ", "Salz");
    const oldBread = insert("Brot", "Brot");
    const bread = insert("bread", "Brot");
    db.insert(recipes).values({ id: "r1", familyId: "h1", title: "Bread", listType: "KNOWN", createdAt: now, updatedAt: now }).run();
    db.insert(recipeIngredients)
      .values([salt, typed, again, oldBread].map((ingredientId, order) => ({
        recipeId: "r1", ingredientId, quantity: `${order + 1}`, unitId: gram, order,
      })))
      .run();

    expect(mergeDuplicateIngredients(db)).toHaveLength(3);
    const rows = db.select().from(recipeIngredients).orderBy(recipeIngredients.order).all();
    expect(rows.map((row) => row.ingredientId)).toEqual([salt, salt, salt, bread]);
    expect(rows.map((row) => row.quantity)).toEqual(["1", "2", "3", "4"]);
    // Nothing left to do, and seeding brings nothing back.
    const count = db.select().from(ingredients).all().length;
    seed(db);
    expect(mergeDuplicateIngredients(db)).toEqual([]);
    expect(db.select().from(ingredients).all()).toHaveLength(count);
  });

  it("leaves the seeded ones and those that differ in one language", () => {
    const db = createTestDb();
    seed(db);
    createIngredient(db, { nameEn: "heavy cream", nameDe: "Sahne" });
    createIngredient(db, { nameEn: "clarified butter", nameDe: "Butter" });
    createIngredient(db, { nameEn: "Paprika", nameDe: "Paprika" });
    expect(mergeDuplicateIngredients(db)).toEqual([]);
  });

  it("keeps a category the merged one had", () => {
    const db = createTestDb();
    const kept = createIngredient(db, { nameEn: "quark", nameDe: "Speisequark" });
    createIngredient(db, { nameEn: "Quark", nameDe: "Quark", category: "DAIRY" });
    mergeDuplicateIngredients(db);
    expect(db.select().from(ingredients).all()).toMatchObject([{ id: kept.id, category: "DAIRY" }]);
  });
});
