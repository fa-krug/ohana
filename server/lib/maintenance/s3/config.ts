// The settings of the backup to S3-compatible storage, as the backup uses them: from the server's
// settings (Settings → Administration in the app, lib/settings/), or for the restore, whose database
// isn't there yet, from the environment (BACKUP_S3_*) or its flags (scripts/restore-s3.ts). Off while
// nothing is set; half a setup is an error, never a silent "off": a backup nobody makes is worse than
// none set up.

import { isPrivateAddress } from "@/lib/assistant/net";
import { serverSettings } from "@/lib/settings/current";
import { encryptionKeyBytes, type ServerSettings } from "@/lib/settings/schema";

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

/** The settings as text ("": not set). */
export interface BackupS3Input {
  endpoint: string;
  bucket: string;
  region: string;
  prefix: string;
  accessKeyId: string;
  secretAccessKey: string;
  pathStyle: boolean;
  encryptionKey: string;
}

type Labels = Record<keyof BackupS3Input, string>;

const ENV_LABELS: Labels = {
  endpoint: "BACKUP_S3_ENDPOINT", bucket: "BACKUP_S3_BUCKET", region: "BACKUP_S3_REGION", prefix: "BACKUP_S3_PREFIX",
  accessKeyId: "BACKUP_S3_ACCESS_KEY_ID", secretAccessKey: "BACKUP_S3_SECRET_ACCESS_KEY", pathStyle: "BACKUP_S3_PATH_STYLE",
  encryptionKey: "BACKUP_S3_ENCRYPTION_KEY",
};

/** The names the app shows. */
const SETTING_LABELS: Labels = {
  endpoint: "endpoint", bucket: "bucket", region: "region", prefix: "prefix", accessKeyId: "access key ID",
  secretAccessKey: "secret access key", pathStyle: "path style", encryptionKey: "encryption key",
};

const REQUIRED = ["endpoint", "bucket", "accessKeyId", "secretAccessKey"] as const;

/** The storage's address: http(s), without keys or a query. */
function checkedEndpoint(text: string, labels: Labels): URL {
  let endpoint: URL;
  try {
    endpoint = new URL(text);
  } catch {
    throw new Error(`${labels.endpoint} must be an address like https://s3.example.com`);
  }
  if (endpoint.protocol !== "https:" && endpoint.protocol !== "http:") {
    throw new Error(`${labels.endpoint} must start with https://`);
  }
  if (endpoint.username || endpoint.password || endpoint.search || endpoint.hash) {
    throw new Error(`${labels.endpoint} must be only the service's address, without keys or a query`);
  }
  return endpoint;
}

/** The encryption key's bytes; null without one. */
function checkedEncryptionKey(text: string, labels: Labels): Buffer | null {
  if (!text) return null;
  const key = encryptionKeyBytes(text);
  if (!key) throw new Error(`${labels.encryptionKey} must be 32 random bytes: openssl rand -base64 32`);
  return key;
}

/** The settings, or null when the backup isn't set up at all. Throws, without naming a secret's
 *  value, when only a part is set or something can't be right. `keyCounts`: an encryption key alone
 *  is half a setup (from the environment: whoever made one believes there is a backup); in the app's
 *  settings it is kept while the backup is off. */
export function makeBackupConfig(input: BackupS3Input, labels: Labels, keyCounts: boolean): BackupS3Config | null {
  const value = (k: keyof BackupS3Input) => String(input[k] ?? "").trim();
  const missing = REQUIRED.filter((k) => !value(k));
  if (missing.length === REQUIRED.length && !(keyCounts && value("encryptionKey"))) return null;
  if (missing.length) throw new Error(`The backup isn't set up completely: ${missing.map((k) => labels[k]).join(", ")} missing`);

  const endpoint = checkedEndpoint(value("endpoint"), labels);
  const bucket = value("bucket");
  if (!/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(bucket)) throw new Error(`${labels.bucket} isn't a bucket's name`);
  const prefix = value("prefix").replace(/^\/+|\/+$/g, "");
  if (prefix.split("/").some((part) => part === "." || part === ".." || (!part && prefix))) {
    throw new Error(`${labels.prefix} must be a plain folder like ohana`);
  }
  const encryptionKey = checkedEncryptionKey(value("encryptionKey"), labels);
  return {
    endpoint: `${endpoint.origin}${endpoint.pathname.replace(/\/+$/, "")}`,
    bucket,
    region: value("region") || "us-east-1",
    prefix,
    accessKeyId: value("accessKeyId"),
    secretAccessKey: value("secretAccessKey"),
    pathStyle: input.pathStyle,
    encryptionKey,
  };
}

type Env = Record<string, string | undefined>;

/** From the environment's BACKUP_S3_* (the restore; and what the first start takes over). */
export function backupConfig(env: Env): BackupS3Config | null {
  const v = (name: string) => env[name]?.trim() ?? "";
  return makeBackupConfig(
    {
      endpoint: v(ENV_LABELS.endpoint), bucket: v(ENV_LABELS.bucket), region: v(ENV_LABELS.region), prefix: v(ENV_LABELS.prefix),
      accessKeyId: v(ENV_LABELS.accessKeyId), secretAccessKey: v(ENV_LABELS.secretAccessKey),
      pathStyle: !/^(0|false|no|off)$/i.test(v(ENV_LABELS.pathStyle)), encryptionKey: v(ENV_LABELS.encryptionKey),
    },
    ENV_LABELS,
    true,
  );
}

/** From the server's settings. */
export function backupConfigOf(s3: ServerSettings["backup"]["s3"]): BackupS3Config | null {
  return makeBackupConfig(
    {
      endpoint: s3.endpoint ?? "", bucket: s3.bucket ?? "", region: s3.region, prefix: s3.prefix, accessKeyId: s3.accessKeyId ?? "",
      // leuchtfeuer:ignore gitleaks:generic-api-key field names only: the values come from the sealed settings
      secretAccessKey: s3.secretAccessKey ?? "", pathStyle: s3.pathStyle, encryptionKey: s3.encryptionKey ?? "",
    },
    SETTING_LABELS,
    false,
  );
}

/** Whether this server backs up to S3-compatible storage: false too while the settings are
 *  incomplete or wrong (nothing is backed up then; the worker records the reason). */
export function backupConfigured(settings: ServerSettings = serverSettings()): boolean {
  try {
    return backupConfigOf(settings.backup.s3) !== null;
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
      "the endpoint uses http://: the backup crosses the internet "
      + (config.encryptionKey ? "without TLS" : "unencrypted; use https:// or set an encryption key"),
    );
  }
  return warnings;
}

/** A private address or a name only the own network knows (a container, nas.lan, box.home.arpa). */
function isLocalHost(hostname: string): boolean {
  return isPrivateAddress(hostname) || /\.home(\.arpa)?$/i.test(hostname);
}
