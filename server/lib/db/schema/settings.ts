import { integer, sqliteTable, text } from "drizzle-orm/sqlite-core";
import { users } from "../schema";

// ---- the server's settings (lib/settings/): what administrators change in the app ----

/** One setting by its key ("backup.keep", "modules.disabled", …), its value as JSON; secrets sealed
 *  (lib/secrets.ts). Rows are never deleted: a removed secret is stored as null. `updated_at` only
 *  grows (lib/settings/store.ts), so its maximum tells the processes that something changed. */
export const serverSettings = sqliteTable("server_settings", {
  key: text("key").primaryKey(),
  value: text("value").notNull(),
  updatedAt: integer("updated_at", { mode: "timestamp_ms" }).notNull(),
  updatedById: text("updated_by_id").references(() => users.id, { onDelete: "set null" }),
});
