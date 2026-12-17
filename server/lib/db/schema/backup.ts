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

/** How the backup is doing (one row, id 1): the last complete run, the newest database copy in the
 *  bucket, what still waits and the last error (null once a run goes through). */
export const backupState = sqliteTable("backup_state", {
  id: integer("id").primaryKey(),
  lastAt: integer("last_at", { mode: "timestamp_ms" }),
  /** The newest database copy in the bucket: ohana-YYYY-MM-DD.db. */
  lastDatabase: text("last_database"),
  pending: integer("pending").notNull().default(0),
  error: text("error"),
  updatedAt: integer("updated_at", { mode: "timestamp_ms" }).notNull(),
});
