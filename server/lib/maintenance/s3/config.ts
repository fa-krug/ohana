// The settings of the backup to S3-compatible storage (BACKUP_S3_*). Off while nothing is set;
// half a setup is an error, never a silent "off": a backup nobody makes is worse than none set up.

import { isPrivateAddress } from "@/lib/assistant/net";

export interface BackupS3Config {
  /** The service's address without a slash at the end, e.g. https://s3.eu-central-1.amazonaws.com. */
  endpoint: string;
  bucket: string;
  region: string;
  /** A folder in the bucket, without slashes around it ("": the bucket's root). */
  prefix: string;
  accessKeyId: string;
  secretAccessKey: string;
  /** https://host/bucket/key instead of https://bucket.host/key. */
  pathStyle: boolean;
  /** 32 bytes; null: the copies aren't encrypted by Ohana. */
  encryptionKey: Buffer | null;
}

type Env = Record<string, string | undefined>;

const REQUIRED = [
  "BACKUP_S3_ENDPOINT", "BACKUP_S3_BUCKET", "BACKUP_S3_ACCESS_KEY_ID", "BACKUP_S3_SECRET_ACCESS_KEY",
] as const;

const value = (env: Env, name: string) => env[name]?.trim() ?? "";

/** 32 random bytes as base64 (`openssl rand -base64 32`) or hex (`openssl rand -hex 32`). */
function parseKey(raw: string): Buffer | null {
  if (!raw) return null;
  const key = /^[0-9a-f]{64}$/i.test(raw) ? Buffer.from(raw, "hex") : Buffer.from(raw, "base64");
  if (key.length !== 32) {
    throw new Error("BACKUP_S3_ENCRYPTION_KEY must be 32 random bytes: openssl rand -base64 32");
  }
  return key;
}

/** The settings, or null when the backup isn't set up at all. Throws, without naming a secret's
 *  value, when only a part is set or something can't be right. */
export function backupConfig(env: Env = process.env): BackupS3Config | null {
  const missing = REQUIRED.filter((name) => !value(env, name));
  // A key alone counts too: whoever made one believes there is a backup.
  if (missing.length === REQUIRED.length && !value(env, "BACKUP_S3_ENCRYPTION_KEY")) return null;
  if (missing.length) throw new Error(`The backup isn't set up completely: ${missing.join(", ")} missing`);

  let endpoint: URL;
  try {
    endpoint = new URL(value(env, "BACKUP_S3_ENDPOINT"));
  } catch {
    throw new Error("BACKUP_S3_ENDPOINT must be an address like https://s3.example.com");
  }
  if (endpoint.protocol !== "https:" && endpoint.protocol !== "http:") {
    throw new Error("BACKUP_S3_ENDPOINT must start with https://");
  }
  if (endpoint.username || endpoint.password || endpoint.search || endpoint.hash) {
    throw new Error("BACKUP_S3_ENDPOINT must be only the service's address, without keys or a query");
  }
  const bucket = value(env, "BACKUP_S3_BUCKET");
  if (!/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(bucket)) throw new Error("BACKUP_S3_BUCKET isn't a bucket's name");
  const prefix = value(env, "BACKUP_S3_PREFIX").replace(/^\/+|\/+$/g, "");
  if (prefix.split("/").some((part) => part === "." || part === ".." || (!part && prefix))) {
    throw new Error("BACKUP_S3_PREFIX must be a plain folder like ohana");
  }
  return {
    endpoint: `${endpoint.origin}${endpoint.pathname.replace(/\/+$/, "")}`,
    bucket,
    region: value(env, "BACKUP_S3_REGION") || "us-east-1",
    prefix,
    accessKeyId: value(env, "BACKUP_S3_ACCESS_KEY_ID"),
    secretAccessKey: value(env, "BACKUP_S3_SECRET_ACCESS_KEY"),
    pathStyle: !/^(0|false|no|off)$/i.test(value(env, "BACKUP_S3_PATH_STYLE")),
    encryptionKey: parseKey(value(env, "BACKUP_S3_ENCRYPTION_KEY")),
  };
}

/** Whether this server backs up to S3-compatible storage: false too while the settings are
 *  incomplete or wrong (nothing is backed up then; the worker records the reason). */
export function backupConfigured(): boolean {
  try {
    return backupConfig() !== null;
  } catch {
    return false;
  }
}

/** What to say at start about settings that work but shouldn't stay: plain http to a host that
 *  isn't on the own network (the keys never go over the wire, what is backed up does). */
export function configWarnings(config: BackupS3Config): string[] {
  const warnings: string[] = [];
  const url = new URL(config.endpoint);
  if (url.protocol === "http:" && !isLocalHost(url.hostname)) {
    warnings.push(
      "BACKUP_S3_ENDPOINT uses http://: the backup crosses the internet "
      + (config.encryptionKey ? "without TLS" : "unencrypted; use https:// or set BACKUP_S3_ENCRYPTION_KEY"),
    );
  }
  return warnings;
}

/** A private address or a name only the own network knows (a container, nas.lan, box.home.arpa). */
function isLocalHost(hostname: string): boolean {
  return isPrivateAddress(hostname) || /\.home(\.arpa)?$/i.test(hostname);
}
