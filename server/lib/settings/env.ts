// Taking over the environment, once: before settings lived in the app, they were environment
// variables. At start each one that has no row yet and whose value differs from the default is
// written into `server_settings` (secrets sealed) and logged; a row is never overwritten (INSERT …
// ON CONFLICT DO NOTHING, so the server and the worker starting together take it over once). From
// then on the environment's value is ignored: a warning at every start while it is still set to
// something else than the setting in effect (who set it may think it counts), a note when it holds
// that very value (it changes nothing; a compose file not updated yet still passes the old default).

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
  /** Of those, the ones set to something else than the setting in effect (warned about). */
  differing: string[];
}

/** The variable's value for a setting taken from the environment; null when there is none to take. */
function envValue(leaf: (typeof LEAVES)[number], env: Env): string | null {
  if (!leaf.env || !leaf.fromEnv) return null;
  const raw = env[leaf.env];
  if (raw === undefined) return null;
  // Empty meant "not set", except for the services, where it turned them off.
  return raw.trim() === "" && !leaf.key.startsWith("services.") ? null : raw;
}

/** The variable's value as its setting would hold it, or why it can't. */
function parseEnv(leaf: (typeof LEAVES)[number], raw: string): { ok: true; value: unknown } | { ok: false; message: string } {
  const fromEnv = leaf.fromEnv!(raw);
  return fromEnv === undefined ? { ok: false, message: "not a number" } : checkLeaf(leaf, fromEnv);
}

const same = (a: unknown, b: unknown) => JSON.stringify(a) === JSON.stringify(b);

/** One variable's value into its setting, unless it is the default: whether it was taken over or
 *  stays as it is. */
function takeOver(db: Db, leaf: (typeof LEAVES)[number], value: unknown, now: Date): "imported" | "set" {
  if (same(value, getPath(DEFAULT_SETTINGS, leaf.key))) return "set";
  const stored = leaf.secret && typeof value === "string" ? getSecretBox().seal(value) : value;
  const inserted = db.insert(settingsTable)
    .values({ key: leaf.key, value: JSON.stringify(stored), updatedAt: now, updatedById: null })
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
  const result: TakeOverResult = { imported: [], ignored: [], differing: [] };
  const where = (name: string) => `${name} now lives in the app's administration (Settings → Administration)`;

  const existing = new Set(db.select({ key: settingsTable.key }).from(settingsTable).all().map((r) => r.key));
  const leftOver: { leaf: (typeof LEAVES)[number] & { env: string }; parsed: ReturnType<typeof parseEnv> }[] = [];
  for (const leaf of LEAVES) {
    const raw = envValue(leaf, env);
    if (raw === null || !leaf.env) continue;
    const parsed = parseEnv(leaf, raw);
    if (!existing.has(leaf.key)) {
      if (!parsed.ok) {
        warn?.(`${leaf.env} isn't valid (${parsed.message}) and isn't taken over: set it in the app`);
        continue;
      }
      if (takeOver(db, leaf, parsed.value, now) === "imported") {
        result.imported.push(leaf.env);
        log(`${where(leaf.env)}; the environment value was taken over and is no longer read`);
        continue;
      }
    }
    leftOver.push({ leaf: leaf as (typeof LEAVES)[number] & { env: string }, parsed });
  }
  const settings = getSettings(db, { force: result.imported.length > 0 });
  for (const { leaf, parsed } of leftOver) {
    result.ignored.push(leaf.env);
    const it = where(leaf.env).replace(/^\S+ /, "it ");
    if (parsed.ok && same(parsed.value, getPath(settings, leaf.key))) {
      log(`${leaf.env} is still set in the environment, to the value in effect, but no longer read: ${it}; it can be removed from the environment`);
      continue;
    }
    result.differing.push(leaf.env);
    warn?.(`${leaf.env} is set in the environment but no longer read, and the app's value is used: ${it}; remove it from the environment`);
  }
  return result;
}
