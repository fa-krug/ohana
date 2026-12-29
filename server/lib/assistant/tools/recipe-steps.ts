// Which ingredients a recipe's steps use, for the assistant's save_recipe: a step names the recipe's
// ingredients (and how much of them), the app shows them under its text. The recipe refers to its
// ingredients by their order; the steps' amounts never add up to more than the recipe has
// (lib/meals/domain/recipes/step-validation.ts), so what's wrong is said here by name.

import { inArray } from "drizzle-orm";
import { HttpError } from "@/lib/api/http";
import type { Db } from "@/lib/db";
import { ingredients, units } from "@/lib/db/schema";
import { Decimal } from "@/lib/meals/domain/decimal";
import type { UpsertIngredientInput, UpsertStepInput, UpsertStepIngredientInput } from "@/lib/meals/recipes/upsert";

export const stepSpec = {
  type: "object",
  properties: {
    text: { type: "string", description: "The instruction, without the amounts of its ingredients" },
    ingredients: {
      type: "array",
      description:
        "The recipe's ingredients this step uses. Left out, a step whose text stays the same keeps the ones it has; [] for none",
      items: {
        type: "object",
        properties: {
          name: { type: "string", description: "As in the recipe's ingredients" },
          quantity: { type: "number", description: "In the ingredient's unit; left out: all that the other steps leave" },
        },
        required: ["name"],
      },
    },
  },
  required: ["text"],
};

const fold = (s: unknown) => (typeof s === "string" ? s.normalize("NFC").trim().replace(/\s+/g, " ").toLowerCase() : "");

/** An ingredient of the recipe being saved: what it may be called, how much of it is left for the steps. */
interface Available {
  order: number;
  label: string;
  names: Set<string>;
  unit: string;
  total: Decimal;
  left: Decimal;
}

function available(db: Db, list: UpsertIngredientInput[], lang: string): Available[] {
  const ids = list.flatMap((i) => (i.ingredientId === null ? [] : [i.ingredientId]));
  const known = new Map(
    (ids.length ? db.select().from(ingredients).where(inArray(ingredients.id, ids)).all() : []).map((i) => [i.id, i]),
  );
  const unitOf = new Map(db.select().from(units).all().map((u) => [u.id, u.abbreviation]));
  return list.map((i) => {
    const row = i.ingredientId === null ? undefined : known.get(i.ingredientId);
    const names = [i.nameEn, i.nameDe, row?.nameEn, row?.nameDe];
    const label = (lang === "de" ? [row?.nameDe, i.nameDe] : [row?.nameEn, i.nameEn]).find(Boolean) ?? "?";
    const total = new Decimal(i.quantity);
    return { order: i.order, label, names: new Set(names.map(fold).filter(Boolean)), unit: unitOf.get(i.unitId) ?? "", total, left: total };
  });
}

interface StepArg {
  instruction: string;
  /** null: not said. */
  uses: { name: string; quantity: Decimal | null }[] | null;
}

function stepArg(raw: unknown): StepArg {
  if (typeof raw === "string") return { instruction: raw.trim(), uses: null };
  const o = (raw && typeof raw === "object" ? raw : {}) as Record<string, unknown>;
  const instruction = typeof o.text === "string" ? o.text.trim() : "";
  if (!instruction) throw new HttpError(400, "Every step needs a text");
  if (o.ingredients === undefined || o.ingredients === null) return { instruction, uses: null };
  if (!Array.isArray(o.ingredients) || o.ingredients.length > 100) {
    throw new HttpError(400, "A step's ingredients must be a list (at most 100)");
  }
  const uses = o.ingredients.map((entry) => {
    const u = (typeof entry === "string" ? { name: entry } : entry ?? {}) as Record<string, unknown>;
    if (!fold(u.name)) throw new HttpError(400, "Every ingredient of a step needs a name");
    if (u.quantity === undefined || u.quantity === null || u.quantity === "") return { name: String(u.name), quantity: null };
    const text = String(u.quantity).trim().replace(",", ".");
    if (!/^\d+(\.\d+)?$/.test(text) || Number(text) <= 0) {
      throw new HttpError(400, `quantity must be a number above 0 (got "${String(u.quantity)}")`);
    }
    return { name: String(u.name), quantity: new Decimal(text) };
  });
  return { instruction, uses };
}

/** The recipe's ingredient a step means: of several with that name the first with enough left. */
function pick(all: Available[], name: string, quantity: Decimal | null): Available {
  const named = all.filter((a) => a.names.has(fold(name)));
  if (!named.length) {
    throw new HttpError(404, `The recipe has no ingredient "${name}". Its ingredients are: ${all.map((a) => a.label).join(", ") || "(none)"}`);
  }
  const fits = named.find((a) => (quantity ? a.left.gte(quantity) : a.left.gt(0)));
  if (fits) return fits;
  const a = named[0];
  throw new HttpError(
    400,
    `The steps use more ${a.label} than the recipe has (${a.total} ${a.unit}); ${a.left} ${a.unit} are left for this step. Give each step's quantity`,
  );
}

const amount = (order: number, quantity: Decimal): UpsertStepIngredientInput => ({ recipeIngredientOrder: order, quantity: quantity.toString() });

/** The steps by hand as the assistant gave them, with the ingredients they use. `before`: the recipe's
 *  steps so far; one by hand whose text stays the same keeps its ingredients unless told others, those
 *  with the machine stay as they are. */
export function manualSteps(
  db: Db,
  args: unknown[],
  recipe: { ingredients: UpsertIngredientInput[]; steps: UpsertStepInput[] },
  lang: string,
): UpsertStepInput[] {
  const all = available(db, recipe.ingredients, lang);
  const machine = recipe.steps.filter((s) => s.method === "MACHINE");
  const old = recipe.steps.filter((s) => s.method === "MANUAL");
  const steps = args.map(stepArg).filter((s) => s.instruction).map((s) => {
    if (s.uses) return { ...s, kept: [] as UpsertStepIngredientInput[] };
    const same = old.findIndex((o) => fold(o.instruction) === fold(s.instruction));
    return { ...s, kept: same < 0 ? [] : old.splice(same, 1)[0].ingredients };
  });
  const take = (a: Available, quantity: Decimal) => {
    a.left = a.left.minus(quantity);
    return amount(a.order, quantity);
  };

  // What is said or stays first, so "all that's left" is what the other steps leave.
  for (const s of machine) for (const u of s.ingredients) take(all.find((a) => a.order === u.recipeIngredientOrder)!, new Decimal(u.quantity));
  const taken = steps.map((s) => {
    const uses = (s.uses ?? []).map((u) => (u.quantity ? take(pick(all, u.name, u.quantity), u.quantity) : null));
    // A kept amount another step took meanwhile goes; the one told counts.
    return { uses, step: s };
  });
  const kept = steps.map((s) =>
    s.kept.flatMap((u) => {
      const a = all.find((x) => x.order === u.recipeIngredientOrder);
      const quantity = a && Decimal.min(a.left, u.quantity);
      return a && quantity?.gt(0) ? [take(a, quantity)] : [];
    })
  );
  return taken.map(({ uses, step }, i) => {
    const used = uses.map((u, k) => {
      if (u) return u;
      const a = pick(all, step.uses![k].name, null);
      return take(a, a.left);
    });
    return {
      method: "MANUAL" as const,
      stepNumber: i + 1,
      instruction: step.instruction,
      programType: "",
      temperature: null,
      durationSeconds: null,
      speed: null,
      turbo: false,
      direction: "",
      weightGrams: null,
      ingredients: merged([...used, ...kept[i]]),
    };
  });
}

/** One entry per ingredient. */
function merged(list: UpsertStepIngredientInput[]): UpsertStepIngredientInput[] {
  const out = new Map<number, Decimal>();
  for (const u of list) out.set(u.recipeIngredientOrder, (out.get(u.recipeIngredientOrder) ?? new Decimal(0)).plus(u.quantity));
  return [...out].map(([order, quantity]) => amount(order, quantity));
}

/** The steps after the recipe's ingredients changed: what a step uses of one that is still there (in the
 *  same unit) stays, in the same proportion; the rest goes. */
export function stepsWithNewIngredients(
  steps: UpsertStepInput[],
  before: UpsertIngredientInput[],
  after: UpsertIngredientInput[],
): UpsertStepInput[] {
  const free = [...after];
  const now = new Map<number, { order: number; from: Decimal; to: Decimal }>();
  for (const b of before) {
    const i = free.findIndex((a) => a.ingredientId !== null && a.ingredientId === b.ingredientId && a.unitId === b.unitId);
    if (i < 0) continue;
    const [a] = free.splice(i, 1);
    now.set(b.order, { order: a.order, from: new Decimal(b.quantity), to: new Decimal(a.quantity) });
  }
  return steps.map((s) => ({
    ...s,
    ingredients: s.ingredients.flatMap((u) => {
      const n = now.get(u.recipeIngredientOrder);
      if (!n || n.from.lte(0)) return [];
      // Rounded down: together never more than the recipe has.
      const quantity = new Decimal(u.quantity).times(n.to).div(n.from).toDecimalPlaces(3, Decimal.ROUND_DOWN);
      return quantity.gt(0) ? [amount(n.order, quantity)] : [];
    }),
  }));
}
