import { index, integer, sqliteTable, text } from "drizzle-orm/sqlite-core";

// ---- the backup to S3-compatible storage (phase 14, lib/maintenance/s3/) ----

/** A file under MEDIA_ROOT that was copied to the bucket, by its path relative to the media root.
 *  `goneSince`: since when the file isn't there any more; its copy is deleted 30 days later. */
export const backupObjects = sqliteTable(
  "backup_objects",
  {
    path: text("path").primaryKey(),
    size: integer("size").notNull(),
    /** The file's modification time, ms since 1970 (with the size: whether it changed). */
    mtime: integer("mtime").notNull(),
    uploadedAt: integer("uploaded_at", { mode: "timestamp_ms" }).notNull(),
    goneSince: integer("gone_since", { mode: "timestamp_ms" }),
  },
  (t) => ({ backupObjectsGoneIdx: index("backup_objects_gone_idx").on(t.goneSince) }),
);

/** How the backup is doing (one row, id 1): when the last complete run began, the newest nightly database copy in
 *  the bucket, what still waits and the last problem (null once a run goes through), for every member
 *  of every family: no path, no id, no address (those are in the worker's log). */
export const backupState = sqliteTable("backup_state", {
  id: integer("id").primaryKey(),
  lastAt: integer("last_at", { mode: "timestamp_ms" }),
  /** The newest database copy in the bucket: ohana-YYYY-MM-DD.db. */
  lastDatabase: text("last_database"),
  /** When the newest database copy in the bucket was made: a nightly one, or one between the nights. */
  databaseAt: integer("database_at", { mode: "timestamp_ms" }),
  /** The state of all families' files (a hash of kb_files_state) the newest copy was made
   *  with: another one by now, and the next is due. */
  filesState: text("files_state"),
  pending: integer("pending").notNull().default(0),
  /** The problem as an English sentence, for older apps. */
  error: text("error"),
  /** The same as JSON: its code and numbers (`Problem`, lib/maintenance/s3/problem.ts). */
  problem: text("problem"),
  updatedAt: integer("updated_at", { mode: "timestamp_ms" }).notNull(),
});

/** Families deleted whose files under MEDIA_ROOT may still be there: written with the deletion, gone
 *  once the files are. A server that died in between finishes at the next cleanup. */
export const deletedFamilies = sqliteTable("deleted_families", {
  familyId: text("family_id").primaryKey(),
  deletedAt: integer("deleted_at", { mode: "timestamp_ms" }).notNull(),
});
