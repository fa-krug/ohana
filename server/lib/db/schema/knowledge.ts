import { sql } from "drizzle-orm";
import { type AnySQLiteColumn, check, index, integer, primaryKey, sqliteTable, text, uniqueIndex } from "drizzle-orm/sqlite-core";
import { families, familyPeople, users } from "../schema";

// ---- the knowledge base (phase 12; the files themselves: phase 14, kb_nodes below) ----
// An index of the family's paperwork: each document's path, metadata, text by page, chunks and a
// card. The files are on the server (`kb_nodes`, a document's `nodeId`) or, with an older app, only in an
// iCloud Drive folder the app reads (no `nodeId`): reading that folder again rebuilds its index. `kb_chunks_fts` (FTS5, external content over
// `kb_chunks`, kept in step by triggers) is hand-written SQL in the migration 0025_knowledge.

/** The family's knowledge folder (one per family for now): the id the app writes into the
 *  folder's marker file so a second device recognises it. `lastManifestAt` / `lastManifestDevice`:
 *  the last non-empty manifest and the device that sent it (the app's settings show them).
 *  `aiScans`: whether the assistant reads the knowledge base: the cards are written and the app
 *  sends every page of PDFs and images to the family's AI (lib/knowledge/scans.ts). Always on: new
 *  folders are made with it (folders.ts), migration 0048 turned on the older ones; the column's default is
 *  only what an insert without it would get. */
export const kbFolders = sqliteTable(
  "kb_folders",
  {
    id: text("id").primaryKey(),
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    createdById: text("created_by_id").references(() => users.id, { onDelete: "set null" }),
    createdAt: integer("created_at", { mode: "timestamp" }).notNull(),
    lastManifestAt: integer("last_manifest_at", { mode: "timestamp_ms" }),
    lastManifestDevice: text("last_manifest_device"),
    aiScans: integer("ai_scans", { mode: "boolean" }).notNull().default(false),
  },
  (t) => ({ kbFoldersFamilyUniq: uniqueIndex("kb_folders_family_uniq").on(t.familyId) }),
);

/** A file of the folder, by its path relative to the folder (NFC, "/" separated). With `nodeId` it
 *  is the index entry of a file on the server: `path`, `name`, `tags`, `size`, `mtime` and `hash`
 *  follow the node, a manifest leaves it alone, and it goes with the node (cascade). `status`:
 *  pending (text waiting for the worker, or with `reader` 0 for a device to read it) | ready (chunked, `indexedAt` set) | failed (`error`) |
 *  missing (the path is no longer in the folder, since `missingSince`; deleted after 30 days) |
 *  excluded (kept out of the index; `missingSince` set while its file is gone). `text` is the
 *  uploaded text, a JSON array of pages, kept so the worker can chunk it again. The card
 *  (`summary`, `facts`, `docDate`, whose it is; `cardStatus`) comes from the worker. Whose it is
 *  shown, filtered and searched by are its people (`kbDocumentPeople`); `personUserId` /
 *  `personPersonId` are only the card's (the AI's) guess, which the people follow until an editor
 *  sets them (`peopleEdited`). `runToken` /
 *  `runUntil` are the worker's lease (lib/knowledge/runner.ts): every change of the text or the
 *  status clears it, so a run that lost it writes nothing. */
export const kbDocuments = sqliteTable(
  "kb_documents",
  {
    id: text("id").primaryKey(),
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    folderId: text("folder_id")
      .notNull()
      .references(() => kbFolders.id, { onDelete: "cascade" }),
    /** The file on the server this is the index entry of (one each); null: a file of a linked folder. */
    nodeId: text("node_id").references((): AnySQLiteColumn => kbNodes.id, { onDelete: "cascade" }),
    /** Its file is in the trash: not listed, found, read or given to the AI until it is restored. */
    trashed: integer("trashed", { mode: "boolean" }).notNull().default(false),
    path: text("path").notNull(),
    /** The path's last part. */
    name: text("name").notNull(),
    /** JSON array of the file's Finder tags. */
    tags: text("tags").notNull().default("[]"),
    size: integer("size").notNull().default(0),
    /** The file's modification time, ms since 1970. */
    mtime: integer("mtime").notNull().default(0),
    /** SHA-256 of the file, lowercase hex. */
    hash: text("hash").notNull(),
    /** Number of pages of `text`. */
    pages: integer("pages").notNull().default(0),
    /** JSON array of page texts. */
    text: text("text").notNull().default("[]"),
    /** The version of the app's reader the text came from (newer readers read scans better: the
     *  manifest asks again for documents an older one read). 0: no device has read the file yet
     *  (one uploaded to the server), so there is no text to index. */
    reader: integer("reader").notNull().default(1),
    /** JSON array of the page numbers whose text the family's AI transcribed from a page scan
     *  (lib/knowledge/scan-runner.ts); emptied whenever the text is replaced. */
    aiPages: text("ai_pages").notNull().default("[]"),
    /** Whether a device read the file (its pages sent to the family's AI) while the family's AI
     *  scans were on; the manifest asks once more for PDFs / images
     *  without it while they are (manifest.ts). */
    scansChecked: integer("scans_checked", { mode: "boolean" }).notNull().default(false),
    /** The text only stands in for the file: its name, folders and tags, from a device that can't
     *  read its format while another can (an iPhone and a Word file). The unread list offers it again
     *  to a device that reads the format (`reads`), whose text replaces it (migration 0049). */
    byName: integer("by_name", { mode: "boolean" }).notNull().default(false),
    status: text("status").notNull().default("pending"),
    error: text("error"),
    summary: text("summary"),
    /** JSON array of facts (each with its verbatim quote); null: no card yet. */
    facts: text("facts"),
    /** JSON array of the card's search words (what the document is called and synonyms, in the
     *  family's and the document's language); null: no card yet, or one made before them. */
    keywords: text("keywords"),
    /** JSON array of every value the document reports (lab results, grades, readings …: name,
     *  value, unit, range, group, date, note and where it is); null: no card yet, or one made
     *  before them. (`values` is an SQL keyword.) */
    values: text("card_values"),
    docDate: text("doc_date"), // YYYY-MM-DD
    /** Whose it is by the card (the AI's guess): an account or a person of the family. While
     *  `peopleEdited` is false the document's people follow it (a trigger, migration 0050). */
    personUserId: text("person_user_id").references(() => users.id, { onDelete: "set null" }),
    personPersonId: text("person_person_id").references(() => familyPeople.id, { onDelete: "set null" }),
    /** An editor set the document's people (PATCH /knowledge/documents/{id}): the card's person no
     *  longer changes them. */
    peopleEdited: integer("people_edited", { mode: "boolean" }).notNull().default(false),
    /** When the current text was chunked; null while it waits (or failed). */
    indexedAt: integer("indexed_at", { mode: "timestamp" }),
    missingSince: integer("missing_since", { mode: "timestamp" }),
    runToken: text("run_token"),
    runUntil: integer("run_until", { mode: "timestamp" }),
    /** The worker's claims of the current text (a lost lease is run again once, then failed);
     *  back to 0 with new text, a reindex or letting it back in. */
    attempts: integer("attempts").notNull().default(0),
    /** The card (lib/knowledge/card.ts): pending (waiting for the worker, or for the family's AI) |
     *  ready | failed (`cardError`) | none (no text to make one of). Back to pending, without
     *  summary, facts, date and person, whenever the chunks change. */
    cardStatus: text("card_status").notNull().default("pending"),
    /** The card runner's lease (lib/knowledge/card-runner.ts), cleared like `runToken`; without
     *  a token `cardRunUntil` is when a card that failed for the time being is tried again. */
    cardRunToken: text("card_run_token"),
    cardRunUntil: integer("card_run_until", { mode: "timestamp" }),
    /** Claims of the current card (a lost lease runs once more, then the card failed). */
    cardAttempts: integer("card_attempts").notNull().default(0),
    /** Temporary failures of the current card (the AI busy or unreachable): each waits longer
     *  (`cardRunUntil` without a token is "not before"), the fifth fails the card. */
    cardRetries: integer("card_retries").notNull().default(0),
    cardError: text("card_error"),
    createdAt: integer("created_at", { mode: "timestamp" }).notNull(),
    updatedAt: integer("updated_at", { mode: "timestamp" }).notNull(),
  },
  (t) => ({
    /** A linked folder's documents only: the files on the server have their own rule (kb_nodes),
     *  and one in the trash may share its path with the one that took its place. */
    kbDocumentsPathUniq: uniqueIndex("kb_documents_path_uniq").on(t.folderId, t.path).where(sql`${t.nodeId} is null`),
    kbDocumentsNodeUniq: uniqueIndex("kb_documents_node_uniq").on(t.nodeId),
    kbDocumentsStatusIdx: index("kb_documents_status_idx").on(t.familyId, t.status),
    /** The worker's queue: pending documents whose lease is free or ran out. */
    kbDocumentsQueueIdx: index("kb_documents_queue_idx").on(t.status, t.runUntil),
    /** The card runner's queue: ready documents waiting for a card. */
    kbDocumentsCardQueueIdx: index("kb_documents_card_queue_idx").on(t.cardStatus, t.status, t.cardRunUntil),
  }),
);

/** Whose a document is: its people in order (`position`), each an account (`userId`) or a person
 *  without one (`personId`) of the family. The card's person (`kbDocuments.personUserId` /
 *  `personPersonId`) while nobody edited them: the trigger `kb_documents_card_person` (hand-written
 *  SQL in migration 0050) puts it here whenever the card's columns are written and
 *  `people_edited` is false. */
export const kbDocumentPeople = sqliteTable(
  "kb_document_people",
  {
    documentId: text("document_id")
      .notNull()
      .references(() => kbDocuments.id, { onDelete: "cascade" }),
    userId: text("user_id").references(() => users.id, { onDelete: "cascade" }),
    personId: text("person_id").references(() => familyPeople.id, { onDelete: "cascade" }),
    position: integer("position").notNull().default(0),
  },
  (t) => ({
    kbDocumentPeopleUserUniq: uniqueIndex("kb_document_people_user_uniq").on(t.documentId, t.userId),
    kbDocumentPeoplePersonUniq: uniqueIndex("kb_document_people_person_uniq").on(t.documentId, t.personId),
    kbDocumentPeopleUserIdx: index("kb_document_people_user_idx").on(t.userId),
    kbDocumentPeoplePersonIdx: index("kb_document_people_person_idx").on(t.personId),
    oneOf: check("kb_document_people_one_of", sql`(${t.userId} is null) <> (${t.personId} is null)`),
  }),
);

/** A piece of a document's text (about 1 000 characters, never across pages), in order (`seq`).
 *  The integer id is the FTS5 rowid and the assistant's source ref (`k:<id>`). */
export const kbChunks = sqliteTable(
  "kb_chunks",
  {
    id: integer("id").primaryKey({ autoIncrement: true }),
    documentId: text("document_id")
      .notNull()
      .references(() => kbDocuments.id, { onDelete: "cascade" }),
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    seq: integer("seq").notNull(),
    /** 1-based page of the document. */
    page: integer("page").notNull(),
    text: text("text").notNull(),
  },
  (t) => ({ kbChunksDocumentIdx: index("kb_chunks_document_idx").on(t.documentId, t.seq) }),
);

/** A page of a document the app sent as a picture (a JPEG under MEDIA_ROOT, `path`) for the
 *  family's AI to transcribe (lib/knowledge/scans.ts, scan-runner.ts): waiting | running | done |
 *  failed (`error`). `forced`: an editor asked for it (sent whatever the family's setting says).
 *  `hash`: the document's hash the scan was made for. The file is deleted once the scan is done or
 *  failed; the row goes with the document's text (replaced) and after 7 days. `runToken` /
 *  `runUntil` are the worker's lease (without a token `runUntil` is "not before": a scan that
 *  failed for the time being); `attempts` its claims, `retries` its temporary failures. */
export const kbPageScans = sqliteTable(
  "kb_page_scans",
  {
    documentId: text("document_id")
      .notNull()
      .references(() => kbDocuments.id, { onDelete: "cascade" }),
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    /** 1-based page of the document. */
    page: integer("page").notNull(),
    hash: text("hash").notNull(),
    path: text("path").notNull(),
    forced: integer("forced", { mode: "boolean" }).notNull().default(false),
    status: text("status").notNull().default("waiting"),
    error: text("error"),
    runToken: text("run_token"),
    runUntil: integer("run_until", { mode: "timestamp" }),
    attempts: integer("attempts").notNull().default(0),
    retries: integer("retries").notNull().default(0),
    createdAt: integer("created_at", { mode: "timestamp" }).notNull(),
    updatedAt: integer("updated_at", { mode: "timestamp" }).notNull(),
  },
  (t) => ({
    pk: primaryKey({ columns: [t.documentId, t.page] }),
    /** The scan runner's queue. */
    kbPageScansQueueIdx: index("kb_page_scans_queue_idx").on(t.status, t.runUntil),
    kbPageScansFamilyIdx: index("kb_page_scans_family_idx").on(t.familyId, t.status),
  }),
);

// ---- the family's files on the server (phase 14, lib/knowledge/files/) ----

/** How far a family's files have changed. `change`: a counter every write raises, each changed
 *  node taking a number of its own; `epoch`: random, so an anchor of another database (or of one
 *  brought back from a backup) is told apart; `prunedChange`: the highest change among the
 *  tombstones already deleted (an anchor before it can't be continued). */
export const kbFilesState = sqliteTable("kb_files_state", {
  familyId: text("family_id")
    .primaryKey()
    .references(() => families.id, { onDelete: "cascade" }),
  epoch: text("epoch").notNull(),
  change: integer("change").notNull().default(0),
  prunedChange: integer("pruned_change").notNull().default(0),
});

/** A file of the family, or its root node (kind "folder", no parent), the parent of every file:
 *  there are no other folders (lib/knowledge/files/flatten.ts made tags of those there were). The
 *  contents are a blob by `hash` (MEDIA_ROOT/files/…, lib/knowledge/files/blobs.ts). `trashedAt`:
 *  when it was put in the trash; `trashedWith`: its own id there (folders took files along once),
 *  null outside the trash. `importedAt` without `reviewedAt`: *New* (the inbox brought it,
 *  no editor has looked yet). `writtenById` / `writtenAt`: who gave it the contents it has, and when
 *  (by an upload, new contents or a restore); null for the root, and where it isn't known. */
export const kbNodes = sqliteTable(
  "kb_nodes",
  {
    id: text("id").primaryKey(),
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    /** The root's id; null only for the family's root node. */
    parentId: text("parent_id").references((): AnySQLiteColumn => kbNodes.id, { onDelete: "cascade" }),
    kind: text("kind").notNull(), // file | folder (only the root)
    /** NFC; "" for the root. */
    name: text("name").notNull(),
    /** The name with its case folded (Macs ignore case). */
    nameKey: text("name_key").notNull(),
    /** SHA-256 of the contents, lowercase hex; null for the root. */
    hash: text("hash"),
    size: integer("size").notNull().default(0),
    /** ms since 1970. */
    mtime: integer("mtime").notNull().default(0),
    writtenById: text("written_by_id").references(() => users.id, { onDelete: "set null" }),
    writtenAt: integer("written_at", { mode: "timestamp_ms" }),
    /** JSON array of Finder tags. */
    tags: text("tags").notNull().default("[]"),
    trashedAt: integer("trashed_at", { mode: "timestamp_ms" }),
    trashedWith: text("trashed_with"),
    importedAt: integer("imported_at", { mode: "timestamp_ms" }),
    reviewedAt: integer("reviewed_at", { mode: "timestamp_ms" }),
    change: integer("change").notNull(),
    createdById: text("created_by_id").references(() => users.id, { onDelete: "set null" }),
    createdAt: integer("created_at", { mode: "timestamp_ms" }).notNull(),
    updatedAt: integer("updated_at", { mode: "timestamp_ms" }).notNull(),
  },
  (t) => ({
    kbNodesNameUniq: uniqueIndex("kb_nodes_name_uniq").on(t.parentId, t.nameKey).where(sql`${t.trashedWith} is null`),
    kbNodesRootUniq: uniqueIndex("kb_nodes_root_uniq").on(t.familyId).where(sql`${t.parentId} is null`),
    kbNodesParentIdx: index("kb_nodes_parent_idx").on(t.parentId, t.nameKey),
    kbNodesChangeIdx: index("kb_nodes_change_idx").on(t.familyId, t.change),
    kbNodesHashIdx: index("kb_nodes_hash_idx").on(t.familyId, t.hash),
    kbNodesTrashedIdx: index("kb_nodes_trashed_idx").on(t.trashedAt),
  }),
);

/** A node deleted for good, so devices hear of it (`/changes`); kept for 90 days. */
export const kbNodeTombstones = sqliteTable(
  "kb_node_tombstones",
  {
    nodeId: text("node_id").primaryKey(),
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    change: integer("change").notNull(),
    deletedAt: integer("deleted_at", { mode: "timestamp_ms" }).notNull(),
  },
  (t) => ({
    kbNodeTombstonesChangeIdx: index("kb_node_tombstones_change_idx").on(t.familyId, t.change),
    kbNodeTombstonesDeletedIdx: index("kb_node_tombstones_deleted_idx").on(t.deletedAt),
  }),
);

/** Contents a file had before (one row per hash), kept for 30 days after they were replaced, with who
 *  wrote them and when (as kbNodes had it). */
export const kbVersions = sqliteTable(
  "kb_versions",
  {
    nodeId: text("node_id")
      .notNull()
      .references(() => kbNodes.id, { onDelete: "cascade" }),
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    hash: text("hash").notNull(),
    size: integer("size").notNull(),
    mtime: integer("mtime").notNull(),
    writtenById: text("written_by_id").references(() => users.id, { onDelete: "set null" }),
    writtenAt: integer("written_at", { mode: "timestamp_ms" }),
    replacedAt: integer("replaced_at", { mode: "timestamp_ms" }).notNull(),
  },
  (t) => ({
    pk: primaryKey({ columns: [t.nodeId, t.hash] }),
    kbVersionsHashIdx: index("kb_versions_hash_idx").on(t.familyId, t.hash),
    kbVersionsReplacedIdx: index("kb_versions_replaced_idx").on(t.replacedAt),
  }),
);

/** The family's tag list beyond the tags its files carry: a tag added before any file has it
 *  (Settings → Knowledge's tags, the assistant's add_tag). `name` as given (NFC, trimmed, as a file's
 *  tags); `nameKey` its lowercase, unique per family: one entry per tag, case ignored. A rename or
 *  removal of the tag on every file takes its entry along (lib/knowledge/tags.ts). `color`: the tag's
 *  color (lib/knowledge/tag-colors.ts, Finder's palette), null: none; a used tag given a color gets
 *  an entry for it. */
export const kbTags = sqliteTable(
  "kb_tags",
  {
    id: text("id").primaryKey(),
    familyId: text("family_id")
      .notNull()
      .references(() => families.id, { onDelete: "cascade" }),
    name: text("name").notNull(),
    nameKey: text("name_key").notNull(),
    color: text("color"),
    createdAt: integer("created_at", { mode: "timestamp" }).notNull(),
  },
  (t) => ({ kbTagsFamilyNameUniq: uniqueIndex("kb_tags_family_name_uniq").on(t.familyId, t.nameKey) }),
);
