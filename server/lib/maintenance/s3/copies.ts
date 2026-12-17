// The database copies in the bucket: the nightly ones (ohana-YYYY-MM-DD.db, the files the worker keeps
// in backups/) and those between the nights (ohana-YYYY-MM-DDTHHMM.db, UTC), made when files changed so
// that a lost server doesn't take the names of a day's documents with it.

import { createHash } from "node:crypto";
import { mkdirSync, rmSync } from "node:fs";
import { join } from "node:path";
import Database from "better-sqlite3";
import { drizzle } from "drizzle-orm/better-sqlite3";
import type { Db } from "@/lib/db";
import * as schema from "@/lib/db/schema";
import { kbFilesState } from "@/lib/db/schema";
import { BACKUP_NAME } from "@/lib/maintenance/backup";
import type { S3Object } from "./client";

/** One between the nights at most this often. */
export const BETWEEN_MS = 60 * 60_000;
/** How many of those are kept. */
export const BETWEEN_KEEP = 5;
const BETWEEN_NAME = /^ohana-(\d{4}-\d{2}-\d{2}T\d{2}\d{2})\.db$/;
const DAY_MS = 24 * 60 * 60_000;
/** The copy being made, beside the nightly ones; hidden, so no other backup takes it. */
const UNFINISHED = ".ohana-between.db.tmp";

export interface DatabaseCopy {
  name: string;
  nightly: boolean;
  /** "2026-11-01", or "2026-11-01T1430" for one between the nights. */
  label: string;
  /** When it was made, ms: what is in it is from before. */
  at: number;
}

/** A copy by its object's name; null for anything else. */
export function databaseCopy(name: string, modified: S3Object["modified"]): DatabaseCopy | null {
  const between = BETWEEN_NAME.exec(name)?.[1];
  if (between) {
    return { name, nightly: false, label: between, at: Date.parse(`${between.slice(0, 13)}:${between.slice(13)}:00Z`) };
  }
  const day = BACKUP_NAME.exec(name)?.[1];
  if (!day) return null;
  // The name only says the day. It went up after it was made, and it was made on that day.
  const start = Date.parse(day);
  return { name, nightly: true, label: day, at: modified === null ? start : Math.min(Math.max(modified, start), start + DAY_MS - 1) };
}

export const betweenName = (now: Date) => `ohana-${now.toISOString().slice(0, 16).replace(":", "")}.db`;

/** The state of all families' files: another one once any of them changed. "" without files. */
export function filesSignature(db: Pick<Db, "select">): string {
  const rows = db.select().from(kbFilesState).orderBy(kbFilesState.familyId).all();
  if (!rows.length) return "";
  return createHash("sha256").update(rows.map((r) => `${r.familyId} ${r.epoch} ${r.change}`).join("\n")).digest("hex");
}

/** The state a nightly copy was made with, from the copy itself; null for one from before there were
 *  files, or that can't be read. */
export function copySignature(path: string): string | null {
  const beside = ["-wal", "-shm"].map((end) => path + end);
  try {
    const sqlite = new Database(path, { readonly: true, fileMustExist: true });
    try {
      return filesSignature(drizzle(sqlite, { schema }));
    } finally {
      sqlite.close();
    }
  } catch {
    return null;
  } finally {
    // Made by looking at it; a copy is whole without them.
    for (const file of beside) rmSync(file, { force: true });
  }
}

export interface BetweenCopy {
  name: string;
  path: string;
  /** At least the files of this state are in it. */
  filesState: string;
  /** When it was begun: everything from before is in it. */
  madeAt: Date;
  remove: () => void;
}

/** A copy of the live database as it is now (SQLite's online backup), to send and remove. */
export async function makeBetweenCopy(db: Db, dir: string, now: Date): Promise<BetweenCopy> {
  const path = join(dir, UNFINISHED);
  const remove = () => rmSync(path, { force: true });
  mkdirSync(dir, { recursive: true });
  remove();
  const filesState = filesSignature(db); // before the copy: it knows that much
  try {
    await (db as Db & { $client: Database.Database }).$client.backup(path);
  } catch (err) {
    remove();
    throw err;
  }
  return { name: betweenName(now), path, filesState, madeAt: now, remove };
}
