// Restores the backup in S3-compatible storage into an empty data folder:
//   docker compose run --rm ohana restore-s3 [--date YYYY-MM-DD | YYYY-MM-DDTHHMM]
//     [--endpoint URL] [--bucket NAME] [--region REGION] [--prefix FOLDER] [--access-key-id ID] [--path-style true|false]
// The storage's settings live in the database this restores, so they come from the flags, else the
// environment (BACKUP_S3_*, read only here), else a question at the terminal. The secret access key
// and the encryption key are never flags: BACKUP_S3_SECRET_ACCESS_KEY / BACKUP_S3_ENCRYPTION_KEY, or
// asked for without echo.
// Refuses when there is a database. Ends with an error when anything is damaged or missing.
import { createInterface } from "node:readline";
import { Writable } from "node:stream";
import { parseArgs } from "node:util";
import { S3Client } from "../lib/maintenance/s3/client";
import { backupConfig } from "../lib/maintenance/s3/config";
import { restoreBackup } from "../lib/maintenance/s3/restore";
import { mediaRoot } from "../lib/meals/images/config";

const USAGE = "Usage: restore-s3 [--date YYYY-MM-DD | YYYY-MM-DDTHHMM] [--endpoint URL] [--bucket NAME] [--region REGION] "
  + "[--prefix FOLDER] [--access-key-id ID] [--path-style true|false]";

/** Flag → the environment variable it stands for. */
const FLAGS = {
  endpoint: "BACKUP_S3_ENDPOINT",
  bucket: "BACKUP_S3_BUCKET",
  region: "BACKUP_S3_REGION",
  prefix: "BACKUP_S3_PREFIX",
  "access-key-id": "BACKUP_S3_ACCESS_KEY_ID",
  "path-style": "BACKUP_S3_PATH_STYLE",
} as const;

type Flag = keyof typeof FLAGS;

function readArguments(): { date?: string; flags: Partial<Record<Flag, string>> } {
  let values: Record<string, string | undefined>;
  try {
    ({ values } = parseArgs({
      options: {
        date: { type: "string" },
        ...Object.fromEntries(Object.keys(FLAGS).map((f) => [f, { type: "string" as const }])),
      },
    }));
  } catch {
    throw new Error(USAGE);
  }
  const { date, ...flags } = values;
  if (date !== undefined && !/^\d{4}-\d{2}-\d{2}(T\d{4})?$/.test(date)) throw new Error(USAGE);
  return { date, flags };
}

/** Asks at the terminal; `hidden`: nothing typed is shown. */
function ask(question: string, hidden = false): Promise<string> {
  let muted = false;
  const output = new Writable({
    write(chunk, encoding, done) {
      if (!muted) process.stdout.write(chunk, encoding);
      done();
    },
  });
  const rl = createInterface({ input: process.stdin, output, terminal: true });
  return new Promise((resolve) => {
    rl.question(question, (answer) => {
      rl.close();
      if (hidden) process.stdout.write("\n");
      resolve(answer.trim());
    });
    muted = hidden;
  });
}

async function storageSettings(flags: Partial<Record<Flag, string>>): Promise<Record<string, string | undefined>> {
  const env: Record<string, string | undefined> = {};
  for (const name of [...Object.values(FLAGS), "BACKUP_S3_SECRET_ACCESS_KEY", "BACKUP_S3_ENCRYPTION_KEY"]) env[name] = process.env[name];
  for (const [flag, name] of Object.entries(FLAGS)) {
    const given = flags[flag as Flag];
    if (given !== undefined) env[name] = given;
  }
  if (!process.stdin.isTTY) return env;
  const questions: [string, string, boolean][] = [
    ["BACKUP_S3_ENDPOINT", "Endpoint (e.g. https://<account id>.r2.cloudflarestorage.com): ", false],
    ["BACKUP_S3_BUCKET", "Bucket: ", false],
    ["BACKUP_S3_REGION", "Region (empty: us-east-1; Cloudflare R2: auto): ", false],
    ["BACKUP_S3_PREFIX", "Prefix, the folder in the bucket (empty: none): ", false],
    ["BACKUP_S3_ACCESS_KEY_ID", "Access key ID: ", false],
    ["BACKUP_S3_SECRET_ACCESS_KEY", "Secret access key (not shown): ", true],
    ["BACKUP_S3_ENCRYPTION_KEY", "Encryption key (not shown; empty: the backup isn't encrypted): ", true],
  ];
  for (const [name, question, hidden] of questions) {
    if (env[name] === undefined) env[name] = await ask(question, hidden);
  }
  return env;
}

async function main(): Promise<void> {
  const { date, flags } = readArguments();
  const config = backupConfig(await storageSettings(flags));
  if (!config) throw new Error(`No storage given: ${USAGE}, the secret access key in BACKUP_S3_SECRET_ACCESS_KEY or at the prompt`);
  // Not lib/db/client: importing it would make the database this restores.
  const databaseFile = process.env.DATABASE_FILE ?? "./data/ohana.db";
  const root = mediaRoot();
  const result = await restoreBackup({
    config, client: new S3Client(config), databaseFile, mediaRoot: root, date, log: (m) => console.log(`[restore] ${m}`),
  });
  console.log(`Restored ${result.database} to ${databaseFile}`);
  console.log(`Restored ${result.files} files (${(result.bytes / 1e6).toFixed(1)} MB) to ${root}`);
  console.log(`The database refers to the contents of ${result.documents} documents and versions, ${result.missing.length} missing`);
  if (result.recovered) console.log(`${result.recovered} files were added after that copy: their names are lost, they are in the folder "Recovered"`);
  if (result.unknown.length) console.log(`${result.unknown.length} files belong to families that copy doesn't know: ${result.unknown[0]}${result.unknown.length > 1 ? " …" : ""}`);
  console.log("The backup's settings came back with the database (Settings → Administration); check them before the server starts backing up again.");
  for (const path of result.missing) console.error(`missing: ${path}`);
  for (const what of result.damaged) console.error(`damaged: ${what}`);
  if (result.missing.length || result.damaged.length) {
    console.error("The restore is incomplete (see above). What could be restored is in place.");
    process.exitCode = 1;
  }
}

main().catch((err: unknown) => {
  console.error(`Restore failed: ${err instanceof Error ? err.message : String(err)}`);
  process.exitCode = 1;
});
