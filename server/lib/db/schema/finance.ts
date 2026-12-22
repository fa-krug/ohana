import { sql } from "drizzle-orm";
import { check, foreignKey, index, integer, primaryKey, sqliteTable, text, uniqueIndex } from "drizzle-orm/sqlite-core";
import { families, users } from "../schema";

// ---- finance (family-planner's family_settings, finance_categories, finance_accounts and
// transactions). Money is integer cents, negative for money going out; days are YYYY-MM-DD.
// The references inside a family (category, account, parent, booking) are composite foreign
// keys without an action: SQLite can't set just one column of a composite key to null, so
// lib/finance/store.ts moves or clears them before it deletes (family-planner's ON DELETE SET
// NULL (column) and delete_finance_category).

/** Per family: the currency, the saved CSV column mappings and the statistic average. */
export const finSettings = sqliteTable("fin_settings", {
  familyId: text("family_id")
    .primaryKey()
    .references(() => families.id, { onDelete: "cascade" }),
  currency: text("currency").notNull().default("EUR"), // ISO 4217
  /** JSON array of CSV mappings (the app's CSV import formats), newest first. */
  csvMappings: text("csv_mappings").notNull().default("[]"),
  /** JSON Benchmark, or null when not set. */
  benchmark: text("benchmark"),
});

/** A category (e.g. Groceries); a tree through parent_id, any depth. It holds money in and out
 *  alike (within it they cancel out). */
export const finCategories = sqliteTable(
  "fin_categories",
  {
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    /** Unique within the family (a slug of the name, e.g. "groceries"). */
    id: text("id").notNull(),
    name: text("name").notNull(),
    color: text("color").notNull(),
    icon: text("icon").notNull().default(""),
    // From when a category was for income or expenses; always "both" since migration 0040.
    kind: text("kind").notNull().default("expense"),
    position: integer("position").notNull().default(0), // among its siblings
    parentId: text("parent_id"),
  },
  (t) => ({
    pk: primaryKey({ columns: [t.familyId, t.id] }),
    parent: foreignKey({ columns: [t.familyId, t.parentId], foreignColumns: [t.familyId, t.id] }),
    finCategoriesParentIdx: index("fin_categories_parent_idx").on(t.familyId, t.parentId),
    kind: check("fin_categories_kind", sql`${t.kind} in ('income', 'expense', 'both')`),
    notSelf: check("fin_categories_parent_not_self", sql`${t.parentId} is null or ${t.parentId} <> ${t.id}`),
  }),
);

/** A bank account, cash or a card; its balance is the opening balance plus its transactions. */
export const finAccounts = sqliteTable(
  "fin_accounts",
  {
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    id: text("id").notNull(), // unique within the family
    name: text("name").notNull(),
    color: text("color").notNull(),
    icon: text("icon").notNull().default(""),
    openingCents: integer("opening_cents").notNull().default(0),
    position: integer("position").notNull().default(0),
  },
  (t) => ({ pk: primaryKey({ columns: [t.familyId, t.id] }) }),
);

/** A transaction. Ones sharing a transfer_id are the legs of one transfer between the family's
 *  accounts; split_of makes it a part of another one (a split booking). */
export const finTransactions = sqliteTable(
  "fin_transactions",
  {
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    id: text("id").notNull(), // uuid
    day: text("day").notNull(), // YYYY-MM-DD
    amountCents: integer("amount_cents").notNull(), // negative: money going out
    payee: text("payee").notNull().default(""),
    description: text("description").notNull().default(""),
    categoryId: text("category_id"),
    note: text("note").notNull().default(""),
    /** Set for imported rows, so the same statement isn't imported twice. */
    importHash: text("import_hash"),
    /** Where it came from: manual (typed, scanned, the assistant), csv (a CSV file) or bank (a
     *  bank sync; also a row a full sync adopted). */
    source: text("source").notNull().default("manual"),
    accountId: text("account_id"),
    transferId: text("transfer_id"),
    splitOf: text("split_of"),
    createdAt: integer("created_at", { mode: "timestamp_ms" }).notNull(),
  },
  (t) => ({
    pk: primaryKey({ columns: [t.familyId, t.id] }),
    category: foreignKey({
      columns: [t.familyId, t.categoryId],
      foreignColumns: [finCategories.familyId, finCategories.id],
    }),
    account: foreignKey({
      columns: [t.familyId, t.accountId],
      foreignColumns: [finAccounts.familyId, finAccounts.id],
    }),
    booking: foreignKey({ columns: [t.familyId, t.splitOf], foreignColumns: [t.familyId, t.id] }),
    finTransactionsDayIdx: index("fin_transactions_day_idx").on(t.familyId, t.day),
    finTransactionsImportHashIdx: uniqueIndex("fin_transactions_import_hash_idx")
      .on(t.familyId, t.importHash)
      .where(sql`${t.importHash} is not null`),
    finTransactionsTransferIdx: index("fin_transactions_transfer_idx")
      .on(t.familyId, t.transferId)
      .where(sql`${t.transferId} is not null`),
    finTransactionsSplitIdx: index("fin_transactions_split_idx")
      .on(t.familyId, t.splitOf)
      .where(sql`${t.splitOf} is not null`),
    finTransactionsAccountIdx: index("fin_transactions_account_idx").on(t.familyId, t.accountId),
    finTransactionsCategoryIdx: index("fin_transactions_category_idx").on(t.familyId, t.categoryId),
    amount: check("fin_transactions_amount", sql`abs(${t.amountCents}) <= 100000000000000`),
  }),
);

// ---- bank sync: an account linked to a bank interface (lib/finance/bank/). Secrets are sealed
// with getSecretBox(); they never go into a DTO, a log or the family's export file.

/** The bank an account syncs with. Goes with its account (deleting it, clearing the finances or
 *  importing a family file drops the link). */
export const finBankLinks = sqliteTable(
  "fin_bank_links",
  {
    familyId: text("family_id").notNull(),
    accountId: text("account_id").notNull(),
    /** A provider of lib/finance/bank/providers.ts, e.g. "comdirect". */
    provider: text("provider").notNull(),
    /** Sealed JSON of the provider's login (comdirect: clientId, clientSecret, username, pin). */
    credentials: text("credentials").notNull(),
    /** Which account at the bank (no spaces, upper case); null: the only one there. */
    iban: text("iban"),
    /** Or a credit card at the bank: the last 4 digits of its number; null: an account. Never
     *  both this and iban. */
    card: text("card"),
    /** Sealed JSON of the provider's session (comdirect: a refresh token and when it expires),
     *  so a sync soon after the last needs no new TAN; null: none. */
    session: text("session"),
    /** The last booking day imported (later syncs start a while before it). */
    syncedThrough: text("synced_through"),
    /** The first booking day the first sync fetched: later syncs never fetch earlier (the
     *  account's days before it came from elsewhere, e.g. CSV files); null: no floor. */
    syncedFrom: text("synced_from"),
    lastSyncAt: integer("last_sync_at", { mode: "timestamp_ms" }),
    /** The account's booked balance at the bank when it was last told (a sync that brought one)
     *  and when; null: not yet. Cleared when the link moves to another account or card. */
    bankBalanceCents: integer("bank_balance_cents"),
    bankBalanceAt: integer("bank_balance_at", { mode: "timestamp_ms" }),
    /** TAN challenges in a row that ended without a confirmed TAN (the bank locks the online
     *  banking after a few): no sync starts at BANK_MAX_UNCONFIRMED. */
    unconfirmedTans: integer("unconfirmed_tans").notNull().default(0),
    /** The bank refused the login (PIN, API credentials) last time: no sync starts until the
     *  link is saved again (a few wrong PINs lock the online banking too). */
    loginRefused: integer("login_refused", { mode: "boolean" }).notNull().default(false),
    createdAt: integer("created_at", { mode: "timestamp_ms" }).notNull(),
    updatedAt: integer("updated_at", { mode: "timestamp_ms" }).notNull(),
  },
  (t) => ({
    pk: primaryKey({ columns: [t.familyId, t.accountId] }),
    account: foreignKey({
      columns: [t.familyId, t.accountId],
      foreignColumns: [finAccounts.familyId, finAccounts.id],
    }).onDelete("cascade"),
  }),
);

/** A sync of a linked account, run by the worker (BankSyncRunner); finished ones are kept a day. */
export const finBankSyncs = sqliteTable(
  "fin_bank_syncs",
  {
    id: text("id").primaryKey(), // uuid
    familyId: text("family_id").notNull(),
    accountId: text("account_id").notNull(),
    /** Who started it; null once the account is gone. */
    userId: text("user_id").references(() => users.id, { onDelete: "set null" }),
    status: text("status").notNull().default("waiting"), // waiting | running | tan | done | failed
    step: text("step"), // login | tan | fetch | import, while it runs
    /** JSON {type: push | photo | sms, image, hint} while status is tan. */
    tan: text("tan"),
    /** The TAN the user typed (sealed) until the worker sent it. */
    tanInput: text("tan_input"),
    /** Imports the bank's whole history (POST …/bank/sync {full: true}): from as far back as the
     *  bank allows, adopting the account's matching transactions (runner.ts). */
    full: integer("full", { mode: "boolean" }).notNull().default(false),
    /** JSON {added, duplicates, transfers, splits, ids[, adopted, unmatched]} once done. */
    result: text("result"),
    error: text("error"),
    runToken: text("run_token"),
    lockedUntil: integer("locked_until", { mode: "timestamp_ms" }),
    createdAt: integer("created_at", { mode: "timestamp_ms" }).notNull(),
    updatedAt: integer("updated_at", { mode: "timestamp_ms" }).notNull(),
  },
  (t) => ({
    account: foreignKey({
      columns: [t.familyId, t.accountId],
      foreignColumns: [finAccounts.familyId, finAccounts.id],
    }).onDelete("cascade"),
    finBankSyncsStatusIdx: index("fin_bank_syncs_status_idx").on(t.status, t.lockedUntil),
    finBankSyncsAccountIdx: index("fin_bank_syncs_account_idx").on(t.familyId, t.accountId, t.createdAt),
  }),
);

// ---- the overview's insights (lib/finance/insights.ts)

/** Insights an editor marked "Looks fine" (a duplicate that isn't one, a transfer that is
 *  income, a payment that isn't regular): hidden for good. The key names the check and what it
 *  is about (e.g. "duplicate:<id>,<id>"); keys of transactions deleted since stay harmless. */
export const finInsightDismissals = sqliteTable(
  "fin_insight_dismissals",
  {
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    key: text("key").notNull(),
    createdById: text("created_by_id").references(() => users.id, { onDelete: "set null" }),
    createdAt: integer("created_at", { mode: "timestamp" }).notNull(),
  },
  (t) => ({ pk: primaryKey({ columns: [t.familyId, t.key] }) }),
);

/** Counts the changes of a family's finances: triggers (hand-written in
 *  drizzle/0056_finance_revisions.sql) raise it with every row written to or deleted from what the
 *  insights are made of (transactions, accounts, categories, settings, bank links, dismissals), in
 *  the same transaction and whichever process writes. lib/finance/insights.ts keeps its answers
 *  until it changes. No row: nothing written yet. */
export const finRevisions = sqliteTable("fin_revisions", {
  familyId: text("family_id")
    .primaryKey()
    .references(() => families.id, { onDelete: "cascade" }),
  revision: integer("revision").notNull(),
});
