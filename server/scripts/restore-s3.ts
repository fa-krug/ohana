// Restores the backup in S3-compatible storage (BACKUP_S3_*) into an empty data folder:
//   docker compose run --rm ohana restore-s3 [--date YYYY-MM-DD | YYYY-MM-DDTHHMM]
// Refuses when there is a database. Ends with an error when anything is damaged or missing.
import { parseArgs } from "node:util";
import { S3Client } from "../lib/maintenance/s3/client";
import { backupConfig } from "../lib/maintenance/s3/config";
import { restoreBackup } from "../lib/maintenance/s3/restore";
import { mediaRoot } from "../lib/meals/images/config";

const USAGE = "Usage: restore-s3 [--date YYYY-MM-DD | YYYY-MM-DDTHHMM]";

function dateArgument(): string | undefined {
  let date: string | undefined;
  try {
    ({ date } = parseArgs({ options: { date: { type: "string" } } }).values);
  } catch {
    throw new Error(USAGE);
  }
  if (date !== undefined && !/^\d{4}-\d{2}-\d{2}(T\d{4})?$/.test(date)) throw new Error(USAGE);
  return date;
}

async function main(): Promise<void> {
  const date = dateArgument();
  const config = backupConfig();
  if (!config) throw new Error("No backup is set up: BACKUP_S3_ENDPOINT, _BUCKET, _ACCESS_KEY_ID and _SECRET_ACCESS_KEY");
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
