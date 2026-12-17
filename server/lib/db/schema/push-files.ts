import { index, integer, primaryKey, sqliteTable, text } from "drizzle-orm/sqlite-core";
import { authTokens, families, users } from "../schema";

// ---- telling the app's File Provider extensions that files changed (phase 14, lib/push/files*.ts) ----

/** A device of the app whose File Provider extension is told of changed files, beside its
 *  notifications (`push_devices`). Tied to the API token that registered it: signing out or
 *  revoking the token removes it. `relay_token` is sealed with lib/secrets.ts. */
export const pushFileDevices = sqliteTable(
  "push_file_devices",
  {
    tokenId: text("token_id")
      .primaryKey()
      .references(() => authTokens.id, { onDelete: "cascade" }),
    userId: text("user_id")
      .notNull()
      .references(() => users.id, { onDelete: "cascade" }),
    relayToken: text("relay_token").notNull(),
    createdAt: integer("created_at", { mode: "timestamp" }).notNull(),
    updatedAt: integer("updated_at", { mode: "timestamp" }).notNull(),
    lastSentAt: integer("last_sent_at", { mode: "timestamp" }),
    lastError: text("last_error"),
  },
  (t) => ({ pushFileDevicesUserIdx: index("push_file_devices_user_idx").on(t.userId) }),
);

/** The device's File Provider domain of each family, and how far it was told of its changes. */
export const pushFileDomains = sqliteTable(
  "push_file_domains",
  {
    tokenId: text("token_id")
      .notNull()
      .references(() => pushFileDevices.tokenId, { onDelete: "cascade" }),
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    /** The domain's identifier: random per device and family, so it says nothing to the relay. */
    domainId: text("domain_id").notNull(),
    /** The state of the family's files last pushed, "<epoch>.<change>" of `kb_files_state`; "":
     *  nothing yet. */
    pushed: text("pushed").notNull().default(""),
  },
  (t) => ({
    pk: primaryKey({ columns: [t.tokenId, t.familyId] }),
    pushFileDomainsFamilyIdx: index("push_file_domains_family_idx").on(t.familyId),
  }),
);
