// Taking over the environment, once: before settings lived in the app, they were environment
// variables. At start each one that has no row yet and whose value differs from the default is
// written into `server_settings` (secrets sealed) and logged; a row is never overwritten (INSERT …
// ON CONFLICT DO NOTHING, so the server and the worker starting together take it over once). From
// then on the environment's value is ignored, with a warning at every start while it is still set.

import type { Db } from "@/lib/db";
import { serverSettings as settingsTable } from "@/lib/db/schema";
import { getSecretBox } from "@/lib/secrets";
import { checkLeaf, DEFAULT_SETTINGS, getPath, LEAVES } from "./schema";
import { getSettings } from "./store";

type Env = Record<string, string | undefined>;

export interface TakeOverResult {
  /** The variables taken over now. */
  imported: string[];
  /** The variables still set but no longer read. */
  ignored: string[];
}

/** The variable's value for a setting taken from the environment; null when there is none to take. */
function envValue(leaf: (typeof LEAVES)[number], env: Env): string | null {
  if (!leaf.env || !leaf.fromEnv) return null;
  const raw = env[leaf.env];
  if (raw === undefined) return null;
  // Empty meant "not set", except for the services, where it turned them off.
  return raw.trim() === "" && !leaf.key.startsWith("services.") ? null : raw;
}

/** One variable's value into its setting, unless it is the default: whether it was taken over, is
 *  invalid (warned about) or stays as it is. */
function takeOver(
  db: Db, leaf: (typeof LEAVES)[number], raw: string, now: Date, warn: ((msg: string) => void) | null,
): "imported" | "invalid" | "set" {
  const fromEnv = leaf.fromEnv!(raw);
  const checked = fromEnv === undefined ? null : checkLeaf(leaf, fromEnv);
  if (!checked?.ok) {
    warn?.(`${leaf.env} isn't valid (${checked && !checked.ok ? checked.message : "not a number"}) and isn't taken over: set it in the app`);
    return "invalid";
  }
  if (JSON.stringify(checked.value) === JSON.stringify(getPath(DEFAULT_SETTINGS, leaf.key))) return "set";
  const value = leaf.secret && typeof checked.value === "string" ? getSecretBox().seal(checked.value) : checked.value;
  const inserted = db.insert(settingsTable)
    .values({ key: leaf.key, value: JSON.stringify(value), updatedAt: now, updatedById: null })
    .onConflictDoNothing()
    .run();
  return inserted.changes > 0 ? "imported" : "set";
}

export function takeOverEnvironment(
  db: Db,
  opts: { env?: Env; now?: Date; log?: (msg: string) => void; warn?: ((msg: string) => void) | null } = {},
): TakeOverResult {
  const env = opts.env ?? process.env;
  const now = opts.now ?? new Date();
  const log = opts.log ?? ((m) => console.log(`[settings] ${m}`));
  const warn = opts.warn === undefined ? (m: string) => console.warn(`[settings] ${m}`) : opts.warn;
  const result: TakeOverResult = { imported: [], ignored: [] };
  const where = (name: string) => `${name} now lives in the app's administration (Settings → Administration)`;

  const existing = new Set(db.select({ key: settingsTable.key }).from(settingsTable).all().map((r) => r.key));
  for (const leaf of LEAVES) {
    const raw = envValue(leaf, env);
    if (raw === null || !leaf.env) continue;
    const taken = existing.has(leaf.key) ? "set" : takeOver(db, leaf, raw, now, warn);
    if (taken === "invalid") continue;
    if (taken === "imported") {
      result.imported.push(leaf.env);
      log(`${where(leaf.env)}; the environment value was taken over and is no longer read`);
      continue;
    }
    result.ignored.push(leaf.env);
    warn?.(`${leaf.env} is set in the environment but no longer read: ${where(leaf.env).replace(/^\S+ /, "it ")}; remove it from the environment`);
  }
  if (result.imported.length) getSettings(db, { force: true });
  return result;
}
