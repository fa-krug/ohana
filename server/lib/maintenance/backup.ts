import { mkdirSync, readdirSync, renameSync, rmSync } from "node:fs";
import { join } from "node:path";
import type Database from "better-sqlite3";

/** A nightly copy's name; its day is the first group. */
export const BACKUP_NAME = /^ohana-(\d{4}-\d{2}-\d{2})\.db$/;

export function backupName(now: Date): string {
  return `ohana-${now.toISOString().slice(0, 10)}.db`;
}

/** Whether today's backup exists already. */
export function hasBackupFor(dir: string, now: Date): boolean {
  try {
    return readdirSync(dir).includes(backupName(now));
  } catch {
    return false;
  }
}

/** The newest copy in `dir`, or null. */
export function newestBackup(dir: string): string | null {
  try {
    return readdirSync(dir).filter((f) => BACKUP_NAME.test(f)).sort().at(-1) ?? null;
  } catch {
    return null;
  }
}

/**
 * Writes a consistent copy of the live database (SQLite's online backup, safe while the
 * app writes) to `dir`/ohana-YYYY-MM-DD.db and keeps the newest `keep` copies. The copy
 * gets its name once it is complete. Off-site: lib/maintenance/s3/ (the server's settings), or a job on the
 * host that copies this folder elsewhere.
 */
export async function backupDatabase(
  sqlite: Database.Database,
  dir: string,
  now: Date,
  keep: number,
): Promise<{ file: string; removed: string[] }> {
  mkdirSync(dir, { recursive: true });
  const file = join(dir, backupName(now));
  const unfinished = `${file}.tmp`;
  rmSync(unfinished, { force: true });
  await sqlite.backup(unfinished);
  renameSync(unfinished, file);
  const backups = readdirSync(dir)
    .filter((f) => BACKUP_NAME.test(f))
    .sort()
    .reverse();
  const removed = backups.slice(Math.max(keep, 1));
  for (const f of removed) rmSync(join(dir, f), { force: true });
  return { file, removed };
}
