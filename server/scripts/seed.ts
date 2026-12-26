// Loads the shared meal seed data (units + ingredients) into DATABASE_FILE. Idempotent;
// docker-entrypoint.sh runs it after the migrations on every `web` boot. Then ingredients that are in the
// list twice become one.
import { db } from "../lib/db/client";
import { mergeDuplicateIngredients } from "../lib/meals/recipes/ingredients";
import { seed } from "../lib/meals/seed";

const n = seed(db);
console.log(`seed data present: ${n.units} units, ${n.ingredients} ingredients`);
for (const { from, into } of mergeDuplicateIngredients(db)) console.log(`merged ingredient "${from}" into "${into}"`);
