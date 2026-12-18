// The server's settings: what administrators change in the app (Settings → Administration), with no
// restart. The environment keeps only the secrets and what the server needs before it can open its
// database (docs/configuration.md); a new setting goes here, never into a new `process.env` read.
//
// Each setting is a leaf with a key ("backup.keep"), a zod schema (which also cleans the value: trims,
// drops a trailing slash), its default and, for those that were environment variables before, the
// variable taken over once at the first start (env.ts). Secrets (`secret: true`) are stored sealed
// and never answered; the API says `hasSecretAccessKey` / `hasEncryptionKey` instead.
//
// Browser-free and without the database: lib/settings/current.ts holds the values a process uses,
// lib/settings/store.ts reads and writes them.

import { z } from "zod";
import { OPTIONAL_MODULES, type OptionalModule } from "@/lib/modules";

export const DEFAULT_PUSH_RELAY_URL = "https://ohana-push.fa-krug.de";
export const DEFAULT_HOLIDAYS_URL = "https://openholidaysapi.org";

/** The zone the process started in (the container's TZ, else the system's): the time zone's default. */
export const STARTUP_TIME_ZONE: string = (() => {
  const env = process.env.TZ?.trim();
  if (env && isTimeZone(env)) return env;
  return Intl.DateTimeFormat().resolvedOptions().timeZone || "UTC";
})();

export function isTimeZone(name: string): boolean {
  try {
    new Intl.DateTimeFormat("en", { timeZone: name });
    return name.length <= 64;
  } catch {
    return false;
  }
}

export interface S3Settings {
  endpoint: string | null;
  bucket: string | null;
  region: string;
  prefix: string;
  pathStyle: boolean;
  accessKeyId: string | null;
}

export interface AdvancedSettings {
  workerTickSeconds: number;
  assistantTickMs: number;
  assistantMaxConcurrent: number;
  assistantNotifyAfterSeconds: number;
  importMaxConcurrent: number;
  bankSyncMaxConcurrent: number;
  knowledgeMaxConcurrent: number;
  knowledgeCardConcurrent: number;
  knowledgeScanConcurrent: number;
  apptTickSeconds: number;
  apptMaxConcurrent: number;
  apptRequestTimeoutSeconds: number;
  apptRunLeaseMinutes: number;
  apptRunRetentionDays: number;
  scheduleJitterPercent: number;
  doctolibConcurrency: number;
  profileCacheTtlDays: number;
}

/** What a process uses: the secrets open (only in memory). */
export interface ServerSettings {
  modules: { disabled: OptionalModule[] };
  /** IANA name, applied to the processes' TZ (lib/settings/current.ts). */
  timeZone: string;
  backup: {
    /** Nightly database copies kept (here and in the bucket); 0: none are made. */
    keep: number;
    /** From this hour (server time) the night's copy is made. */
    hour: number;
    s3: S3Settings & {
      secretAccessKey: string | null;
      /** 32 bytes, base64. */
      encryptionKey: string | null;
    };
  };
  notifications: { notifyHour: number; digestWeekday: number; digestHour: number; digestGeocode: boolean };
  /** "" turns a service off. */
  services: { pushRelayUrl: string; holidaysUrl: string; aiAllowPrivateEndpoint: boolean };
  passkeys: { rpName: string };
  advanced: AdvancedSettings;
}

/** What the admin API answers: no secret, whether there is one. */
export interface PublicSettings extends Omit<ServerSettings, "backup"> {
  backup: {
    keep: number;
    hour: number;
    s3: S3Settings & { hasSecretAccessKey: boolean; hasEncryptionKey: boolean; encryptionKeyId: string | null };
  };
}

export const DEFAULT_SETTINGS: ServerSettings = {
  modules: { disabled: [] },
  timeZone: STARTUP_TIME_ZONE,
  backup: {
    keep: 14,
    hour: 3,
    s3: {
      endpoint: null, bucket: null, region: "us-east-1", prefix: "", pathStyle: true, accessKeyId: null,
      secretAccessKey: null, encryptionKey: null,
    },
  },
  notifications: { notifyHour: 7, digestWeekday: 0, digestHour: 18, digestGeocode: true },
  services: { pushRelayUrl: DEFAULT_PUSH_RELAY_URL, holidaysUrl: DEFAULT_HOLIDAYS_URL, aiAllowPrivateEndpoint: false },
  passkeys: { rpName: "Ohana" },
  advanced: {
    workerTickSeconds: 60,
    assistantTickMs: 1000,
    assistantMaxConcurrent: 4,
    assistantNotifyAfterSeconds: 30,
    importMaxConcurrent: 2,
    bankSyncMaxConcurrent: 4,
    knowledgeMaxConcurrent: 2,
    knowledgeCardConcurrent: 1,
    knowledgeScanConcurrent: 1,
    apptTickSeconds: 15,
    apptMaxConcurrent: 2,
    apptRequestTimeoutSeconds: 30,
    apptRunLeaseMinutes: 30,
    apptRunRetentionDays: 30,
    scheduleJitterPercent: 15,
    doctolibConcurrency: 5,
    profileCacheTtlDays: 7,
  },
};

// ---- the leaves ----

/** How an environment variable's text becomes the setting's value (before the schema checks it);
 *  undefined: not taken over. */
type FromEnv = (raw: string) => unknown;

export interface Leaf {
  /** "backup.s3.endpoint": the path in ServerSettings. */
  key: string;
  schema: z.ZodType;
  /** The environment variable it was before (taken over once, then ignored). */
  env?: string;
  fromEnv?: FromEnv;
  /** Stored sealed, never answered. */
  secret?: boolean;
}

const int = (min: number, max: number) =>
  z.number({ error: "must be a number" })
    .int({ error: "must be a whole number" })
    .min(min, { error: `must be between ${min} and ${max}` })
    .max(max, { error: `must be between ${min} and ${max}` });

const bool = z.boolean({ error: "must be true or false" });

/** An environment number, kept within the setting's range (as the old reads did, more or less). */
const envNumber = (min: number, max: number): FromEnv => (raw) => {
  const n = Number(raw);
  if (!Number.isFinite(n)) return undefined;
  return Math.min(max, Math.max(min, Math.round(n)));
};

const envBool = (raw: string) => /^(1|true|yes|on)$/i.test(raw.trim());
const envText = (raw: string) => raw.trim();
const envOptional = (raw: string) => raw.trim() || null;

/** A nullable text: "" and blanks are null. */
const optionalText = (max: number, check?: (s: string) => boolean, message = "isn't valid") =>
  z.union([z.string({ error: "must be text" }), z.null()], { error: "must be text or null" })
    .transform((s) => (s === null ? null : s.trim() || null))
    .refine((s) => s === null || (s.length <= max && (!check || check(s))), { error: message });

/** An http(s) address without credentials, query or fragment; the slash at its end dropped. "" stays "" (off). */
const serviceUrl = (what: string) =>
  z.string({ error: "must be text" })
    .transform((s) => s.trim().replace(/\/+$/, ""))
    .refine((s) => s === "" || validHttpUrl(s), { error: `must be an http(s) address like https://${what}, or empty to turn it off` });

function validHttpUrl(s: string): boolean {
  try {
    const u = new URL(s);
    return (u.protocol === "https:" || u.protocol === "http:") && !u.username && !u.password && !u.search && !u.hash && s.length <= 500;
  } catch {
    return false;
  }
}

/** The storage's address: http(s), only scheme, host and perhaps a path. */
const endpoint = optionalText(500, validHttpUrl, "must be an address like https://s3.example.com, without keys or a query")
  .transform((s) => (s === null ? null : s.replace(/\/+$/, "")));

const BUCKET_RE = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;

/** A plain folder like "ohana" or "a/b", without slashes around it. */
const prefix = z.string({ error: "must be text" })
  .transform((s) => s.trim().replace(/^\/+|\/+$/g, ""))
  .refine((p) => p.length <= 200 && !(p && p.split("/").some((part) => !part || part === "." || part === "..")), {
    error: "must be a plain folder like ohana",
  });

/** 32 random bytes, base64 (`openssl rand -base64 32`); from the environment also hex. Stored as base64. */
export function encryptionKeyBytes(raw: string): Buffer | null {
  const text = raw.trim();
  const key = /^[0-9a-f]{64}$/i.test(text) ? Buffer.from(text, "hex") : Buffer.from(text, "base64");
  return key.length === 32 ? key : null;
}

const encryptionKey = z.union([z.string({ error: "must be text" }), z.null()], { error: "must be text or null" })
  .refine((s) => s === null || s.trim() === "" || encryptionKeyBytes(s) !== null, {
    error: "must be 32 random bytes, base64-encoded (openssl rand -base64 32)",
  })
  .transform((s) => (s === null || s.trim() === "" ? null : encryptionKeyBytes(s)!.toString("base64")));

const secretText = z.union([z.string({ error: "must be text" }), z.null()], { error: "must be text or null" })
  .refine((s) => s === null || s.trim().length <= 1000, { error: "is too long" })
  .transform((s) => (s === null ? null : s.trim() || null));

const disabledModules = z.array(z.string({ error: "must be module names" }), { error: "must be a list of modules" })
  .refine((list) => list.every((m) => (OPTIONAL_MODULES as readonly string[]).includes(m)), {
    error: `may only name ${OPTIONAL_MODULES.join(", ")}`,
  })
  .transform((list) => OPTIONAL_MODULES.filter((m) => list.includes(m)));

const advanced = (key: keyof AdvancedSettings, env: string, min: number, max: number): Leaf => ({
  key: `advanced.${key}`, schema: int(min, max), env, fromEnv: envNumber(min, max),
});

export const LEAVES: Leaf[] = [
  {
    key: "modules.disabled",
    schema: disabledModules,
    env: "DISABLED_MODULES",
    // Unknown names were ignored.
    fromEnv: (raw) => raw.split(",").map((m) => m.trim().toLowerCase()).filter((m) => (OPTIONAL_MODULES as readonly string[]).includes(m)),
  },
  {
    key: "timeZone",
    schema: z.string({ error: "must be text" }).transform((s) => s.trim())
      .refine(isTimeZone, { error: "must be a time zone like Europe/Berlin" }),
    // TZ isn't taken over: it stays the container's, and is this setting's default.
  },
  { key: "backup.keep", schema: int(0, 365), env: "BACKUP_KEEP", fromEnv: envNumber(0, 365) },
  { key: "backup.hour", schema: int(0, 23), env: "BACKUP_HOUR", fromEnv: envNumber(0, 23) },
  { key: "backup.s3.endpoint", schema: endpoint, env: "BACKUP_S3_ENDPOINT", fromEnv: envOptional },
  {
    key: "backup.s3.bucket",
    schema: optionalText(63, (s) => BUCKET_RE.test(s), "isn't a bucket's name"),
    env: "BACKUP_S3_BUCKET",
    fromEnv: envOptional,
  },
  {
    key: "backup.s3.region",
    schema: z.string({ error: "must be text" }).transform((s) => s.trim())
      .refine((s) => /^[A-Za-z0-9_-]{1,64}$/.test(s), { error: "must be a region like eu-central-1 (Cloudflare R2: auto)" }),
    env: "BACKUP_S3_REGION",
    fromEnv: envText,
  },
  { key: "backup.s3.prefix", schema: prefix, env: "BACKUP_S3_PREFIX", fromEnv: envText },
  { key: "backup.s3.pathStyle", schema: bool, env: "BACKUP_S3_PATH_STYLE", fromEnv: (raw) => !/^(0|false|no|off)$/i.test(raw.trim()) },
  { key: "backup.s3.accessKeyId", schema: optionalText(256), env: "BACKUP_S3_ACCESS_KEY_ID", fromEnv: envOptional },
  { key: "backup.s3.secretAccessKey", schema: secretText, env: "BACKUP_S3_SECRET_ACCESS_KEY", fromEnv: envOptional, secret: true },
  { key: "backup.s3.encryptionKey", schema: encryptionKey, env: "BACKUP_S3_ENCRYPTION_KEY", fromEnv: envOptional, secret: true },
  { key: "notifications.notifyHour", schema: int(0, 23), env: "NOTIFY_HOUR", fromEnv: envNumber(0, 23) },
  { key: "notifications.digestWeekday", schema: int(0, 6), env: "DIGEST_WEEKDAY", fromEnv: envNumber(0, 6) },
  { key: "notifications.digestHour", schema: int(0, 23), env: "DIGEST_HOUR", fromEnv: envNumber(0, 23) },
  { key: "notifications.digestGeocode", schema: bool, env: "DIGEST_GEOCODE", fromEnv: (raw) => raw.trim() !== "0" },
  {
    key: "services.pushRelayUrl",
    schema: serviceUrl("ohana-push.fa-krug.de"),
    env: "PUSH_RELAY_URL",
    fromEnv: (raw) => (raw.trim() === "off" ? "" : raw.trim()),
  },
  { key: "services.holidaysUrl", schema: serviceUrl("openholidaysapi.org"), env: "HOLIDAYS_URL", fromEnv: envText },
  { key: "services.aiAllowPrivateEndpoint", schema: bool, env: "AI_ALLOW_PRIVATE_ENDPOINT", fromEnv: envBool },
  {
    key: "passkeys.rpName",
    schema: z.string({ error: "must be text" }).transform((s) => s.trim())
      .refine((s) => s.length >= 1 && s.length <= 64, { error: "must be 1 to 64 characters" }),
    env: "WEBAUTHN_RP_NAME",
    fromEnv: envText,
  },
  advanced("workerTickSeconds", "WORKER_TICK_SECONDS", 5, 3600),
  advanced("assistantTickMs", "ASSISTANT_TICK_MS", 200, 60_000),
  advanced("assistantMaxConcurrent", "ASSISTANT_MAX_CONCURRENT", 1, 64),
  advanced("assistantNotifyAfterSeconds", "ASSISTANT_NOTIFY_AFTER_SECONDS", 0, 3600),
  advanced("importMaxConcurrent", "IMPORT_MAX_CONCURRENT", 1, 32),
  advanced("bankSyncMaxConcurrent", "BANK_SYNC_MAX_CONCURRENT", 1, 32),
  advanced("knowledgeMaxConcurrent", "KNOWLEDGE_MAX_CONCURRENT", 1, 32),
  advanced("knowledgeCardConcurrent", "KNOWLEDGE_CARD_CONCURRENT", 1, 32),
  advanced("knowledgeScanConcurrent", "KNOWLEDGE_SCAN_CONCURRENT", 1, 32),
  advanced("apptTickSeconds", "APPT_TICK_SECONDS", 5, 3600),
  advanced("apptMaxConcurrent", "APPT_MAX_CONCURRENT", 1, 32),
  advanced("apptRequestTimeoutSeconds", "APPT_REQUEST_TIMEOUT_SECONDS", 1, 600),
  advanced("apptRunLeaseMinutes", "APPT_RUN_LEASE_MINUTES", 1, 1440),
  advanced("apptRunRetentionDays", "APPT_RUN_RETENTION_DAYS", 1, 3650),
  advanced("scheduleJitterPercent", "SCHEDULE_JITTER_PERCENT", 0, 90),
  advanced("doctolibConcurrency", "DOCTOLIB_CONCURRENCY", 1, 32),
  advanced("profileCacheTtlDays", "PROFILE_CACHE_TTL_DAYS", 0, 365),
];

export const LEAF_BY_KEY = new Map(LEAVES.map((l) => [l.key, l]));

/** The API's read-only fields, ignored when an app sends them back. */
export const READ_ONLY_KEYS = new Set(["backup.s3.hasSecretAccessKey", "backup.s3.hasEncryptionKey", "backup.s3.encryptionKeyId"]);

// ---- paths ----

export function getPath(obj: unknown, key: string): unknown {
  let at: unknown = obj;
  for (const part of key.split(".")) {
    if (at === null || typeof at !== "object") return undefined;
    at = (at as Record<string, unknown>)[part];
  }
  return at;
}

export function setPath(obj: Record<string, unknown>, key: string, value: unknown): void {
  const parts = key.split(".");
  let at = obj;
  for (const part of parts.slice(0, -1)) {
    if (at[part] === null || typeof at[part] !== "object") at[part] = {};
    at = at[part] as Record<string, unknown>;
  }
  at[parts.at(-1)!] = value;
}

/** A deep copy of plain data. */
export const copySettings = <T>(s: T): T => structuredClone(s);

/** The defaults with `patch` (a deep partial of ServerSettings) on top: tests and pure functions. */
export function settingsWith(patch: DeepPartial<ServerSettings> = {}, base: ServerSettings = DEFAULT_SETTINGS): ServerSettings {
  const out = copySettings(base) as unknown as Record<string, unknown>;
  for (const leaf of LEAVES) {
    const value = getPath(patch, leaf.key);
    if (value !== undefined) setPath(out, leaf.key, copySettings(value));
  }
  return out as unknown as ServerSettings;
}

export type DeepPartial<T> = { [K in keyof T]?: T[K] extends (infer U)[] ? U[] : T[K] extends object | null ? DeepPartial<T[K]> : T[K] };

/** Checks one leaf's value: the cleaned value, or the message why not. */
export function checkLeaf(leaf: Leaf, value: unknown): { ok: true; value: unknown } | { ok: false; message: string } {
  const parsed = leaf.schema.safeParse(value);
  if (parsed.success) return { ok: true, value: parsed.data };
  return { ok: false, message: parsed.error.issues[0]?.message ?? "isn't valid" };
}
