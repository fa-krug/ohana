// The server's settings in the database (`server_settings`: one row per setting, its value as JSON,
// secrets sealed with getSecretBox()). `getSettings(db)` is what a process asks for: kept in memory,
// with a look at the table's revision (count and newest `updated_at`) at most every SETTINGS_CHECK_MS,
// so the other process sees a change within seconds. Saving checks every field, writes only what
// changed and keeps `updated_at` growing.

import { count, max } from "drizzle-orm";
import { HttpError } from "@/lib/api/http";
import type { Db } from "@/lib/db";
import { serverSettings as settingsTable } from "@/lib/db/schema";
import { backupConfigOf } from "@/lib/maintenance/s3/config";
import { keyId } from "@/lib/maintenance/s3/crypto";
import { getSecretBox } from "@/lib/secrets";
import { overrideSettings, useSettings } from "./current";
import {
  checkLeaf, copySettings, DEFAULT_SETTINGS, getPath, LEAF_BY_KEY, LEAVES, type PublicSettings, READ_ONLY_KEYS,
  type ServerSettings, setPath,
} from "./schema";

/** How often a process looks whether the settings changed. */
export const SETTINGS_CHECK_MS = 2000;

interface Cached {
  rev: string;
  checkedAt: number;
  settings: ServerSettings;
}

let cache = new WeakMap<Db, Cached>();

/** Changes whenever a row is written (rows are never deleted). */
function revision(db: Db): string {
  const row = db.select({ n: count(), at: max(settingsTable.updatedAt) }).from(settingsTable).get();
  return `${row?.n ?? 0}:${row?.at?.getTime() ?? 0}`;
}

/** Reads every row; a value that can't be read (another ENCRYPTION_KEY, an older server's) is
 *  logged and its default used. */
export function loadSettings(db: Db, warn: (msg: string) => void = (m) => console.warn(`[settings] ${m}`)): ServerSettings {
  const out = copySettings(DEFAULT_SETTINGS) as unknown as Record<string, unknown>;
  for (const row of db.select().from(settingsTable).all()) {
    const leaf = LEAF_BY_KEY.get(row.key);
    if (!leaf) continue; // a setting of a newer server
    let value: unknown;
    try {
      value = JSON.parse(row.value);
      if (leaf.secret && typeof value === "string") value = getSecretBox().open(value);
    } catch {
      warn(`${row.key} can't be read${leaf.secret ? " (ENCRYPTION_KEY or AUTH_SECRET changed?): enter it again in the app" : ""}`);
      continue;
    }
    const checked = checkLeaf(leaf, value);
    if (!checked.ok) {
      warn(`${row.key} ${checked.message}: the default is used`);
      continue;
    }
    setPath(out, leaf.key, checked.value);
  }
  return out as unknown as ServerSettings;
}

/** The settings, as this process keeps them (and from now on uses: lib/settings/current.ts). */
export function getSettings(db: Db, opts: { now?: number; force?: boolean } = {}): ServerSettings {
  const now = opts.now ?? Date.now();
  const cached = cache.get(db);
  let settings: ServerSettings;
  if (cached && !opts.force && now - cached.checkedAt < SETTINGS_CHECK_MS) {
    settings = cached.settings;
  } else {
    const rev = revision(db);
    if (cached && cached.rev === rev) {
      cached.checkedAt = now;
      settings = cached.settings;
    } else {
      settings = loadSettings(db);
      cache.set(db, { rev, checkedAt: now, settings });
    }
  }
  useSettings(settings);
  return settings;
}

/** Forgets what was loaded and any override: the defaults until the next getSettings (tests). */
export function resetSettings(): void {
  cache = new WeakMap();
  overrideSettings(null);
  useSettings(copySettings(DEFAULT_SETTINGS));
}

/** What the admin API answers: the secrets only as whether they are there. */
export function publicSettings(s: ServerSettings): PublicSettings {
  const { secretAccessKey, encryptionKey, ...s3 } = s.backup.s3;
  return {
    ...copySettings(s),
    backup: {
      keep: s.backup.keep,
      hour: s.backup.hour,
      s3: {
        ...s3,
        hasSecretAccessKey: secretAccessKey !== null,
        hasEncryptionKey: encryptionKey !== null,
        encryptionKeyId: encryptionKey ? keyId(Buffer.from(encryptionKey, "base64")) : null,
      },
    },
  };
}

/** 400 with what is wrong with each field ("backup.keep: must be between 0 and 365"). */
export class SettingsError extends HttpError {
  constructor(readonly fields: Record<string, string>) {
    super(400, Object.entries(fields).map(([k, m]) => `${k}: ${m}`).join("; "));
    this.name = "SettingsError";
  }
}

/** The leaves a deep partial names, checked: their cleaned values by key. Throws SettingsError. */
export function checkPatch(input: unknown, skip: (key: string) => boolean = () => false): Map<string, unknown> {
  if (input === null || typeof input !== "object" || Array.isArray(input)) throw new HttpError(400, "The settings must be an object");
  const values = new Map<string, unknown>();
  const errors: Record<string, string> = {};
  const walk = (obj: Record<string, unknown>, prefix: string) => {
    for (const [name, value] of Object.entries(obj)) {
      const key = prefix ? `${prefix}.${name}` : name;
      if (skip(key) || READ_ONLY_KEYS.has(key)) continue;
      const leaf = LEAF_BY_KEY.get(key);
      if (leaf) {
        const checked = checkLeaf(leaf, value);
        if (checked.ok) values.set(key, checked.value);
        else errors[key] = checked.message;
      } else if (value !== null && typeof value === "object" && !Array.isArray(value) && LEAVES.some((l) => l.key.startsWith(`${key}.`))) {
        walk(value as Record<string, unknown>, key);
      } else {
        errors[key] = "isn't a setting";
      }
    }
  };
  walk(input as Record<string, unknown>, "");
  if (Object.keys(errors).length) throw new SettingsError(errors);
  return values;
}

export interface SaveOptions {
  /** The administrator who saves. */
  by?: string | null;
  now?: Date;
  /** Changing or removing the backup's encryption key: a new folder in the bucket. */
  confirmEncryptionKeyChange?: boolean;
}

const same = (a: unknown, b: unknown) => JSON.stringify(a) === JSON.stringify(b);

/** Saves a deep partial of the settings (PATCH /admin/settings): every field checked (400 naming
 *  each wrong one), the backup's storage only whole, the encryption key only changed with the
 *  confirmation (409). Returns the settings now in effect. */
export function saveSettings(db: Db, input: unknown, opts: SaveOptions = {}): ServerSettings {
  const changes = checkPatch(input, (key) => key === "confirmEncryptionKeyChange");
  const now = opts.now ?? new Date();
  db.transaction(
    (tx) => {
      const current = loadSettings(tx as unknown as Db);
      const next = copySettings(current) as unknown as Record<string, unknown>;
      const changed = [...changes].filter(([key, value]) => !same(getPath(current, key), value));
      for (const [key, value] of changed) setPath(next, key, value);
      const merged = next as unknown as ServerSettings;

      if (changed.some(([key]) => key.startsWith("backup.s3."))) {
        try {
          backupConfigOf(merged.backup.s3);
        } catch (err) {
          throw new SettingsError({ "backup.s3": err instanceof Error ? err.message : String(err) });
        }
      }
      if (
        current.backup.s3.encryptionKey !== null
        && merged.backup.s3.encryptionKey !== current.backup.s3.encryptionKey
        && opts.confirmEncryptionKeyChange !== true
      ) {
        throw new HttpError(
          409,
          "Changing or removing the backup's encryption key starts a new backup folder in the bucket; the old backup "
          + "stays there and can only be restored with the old key. Send confirmEncryptionKeyChange: true to go ahead.",
        );
      }
      if (!changed.length) return;

      const newest = tx.select({ at: max(settingsTable.updatedAt) }).from(settingsTable).get()?.at?.getTime() ?? 0;
      const at = new Date(Math.max(now.getTime(), newest + 1));
      for (const [key, value] of changed) {
        const leaf = LEAF_BY_KEY.get(key)!;
        const stored = JSON.stringify(leaf.secret && typeof value === "string" ? getSecretBox().seal(value) : value);
        tx.insert(settingsTable)
          .values({ key, value: stored, updatedAt: at, updatedById: opts.by ?? null })
          .onConflictDoUpdate({ target: settingsTable.key, set: { value: stored, updatedAt: at, updatedById: opts.by ?? null } })
          .run();
      }
    },
    { behavior: "immediate" },
  );
  return getSettings(db, { force: true });
}

/** For tests: saves `patch` (confirmed) and makes it the process's settings. */
export function setSettings(db: Db, patch: unknown): ServerSettings {
  return saveSettings(db, patch, { confirmEncryptionKeyChange: true });
}
