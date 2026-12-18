import { readFileSync } from "node:fs";
import Database from "better-sqlite3";
import { drizzle } from "drizzle-orm/better-sqlite3";
import { migrate } from "drizzle-orm/better-sqlite3/migrator";
import { fileURLToPath } from "node:url";
import { dirname, resolve } from "node:path";
import type { Db } from "@/lib/db";
import * as schema from "@/lib/db/schema";

const migrationsFolder = resolve(dirname(fileURLToPath(import.meta.url)), "../../drizzle");

/** A fresh in-memory SQLite DB with all migrations applied. */
export function createTestDb(): Db {
  const sqlite = new Database(":memory:");
  sqlite.pragma("foreign_keys = ON");
  const db = drizzle(sqlite, { schema });
  migrate(db, { migrationsFolder });
  return db;
}

/** Runs the migrations whose tag ("0045_backup_problem") is wanted, in order: to put rows into a
 *  database of before a migration. */
export function applyMigrations(sqlite: Database.Database, wanted: (tag: string) => boolean): void {
  const { entries } = JSON.parse(readFileSync(resolve(migrationsFolder, "meta/_journal.json"), "utf8")) as { entries: { tag: string }[] };
  for (const { tag } of entries.filter((e) => wanted(e.tag))) {
    const parts = readFileSync(resolve(migrationsFolder, `${tag}.sql`), "utf8").split("--> statement-breakpoint");
    for (const part of parts) if (part.trim()) sqlite.exec(part);
  }
}
