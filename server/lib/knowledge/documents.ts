// The documents of the family's knowledge base: one row per file, with the text the app read from
// it, the chunks the worker made of that text and the card. A document with a `nodeId` is the index
// entry of a file on the server (lib/knowledge/files/, which keeps its path, name, tags and hash);
// one without is a file of a folder an older app has linked, known by its path.
//
// Status, and what keeps it straight (the manifest relies on it to bring a document back):
// - pending: text waiting for the worker (`indexedAt` and `error` null); searchable by the chunks
//   it still has after a reindex (a new upload deletes them, so new text has none yet). With
//   `reader` 0 (`UNREAD`) no device has read the file yet: there is no text, the worker leaves it
//   alone and it counts as unread, not as waiting for the worker;
// - ready: chunked (`indexedAt` set);
// - failed: the worker gave up (`error` set, `indexedAt` null);
// - missing: its path is no longer in the folder, since `missingSince` (chunks and card kept;
//   back to one of the above when the file is listed again, deleted after 30 days); a document
//   of the other statuses not listed by the last manifest has `missingSince` too, until a manifest
//   `MISSING_GRACE_MS` later (manifest.ts) leaves it out again and makes it missing;
// - excluded: kept out of the index by an editor (no chunks); stays excluded when its file is
//   gone (`missingSince` set) and comes back, and is deleted 30 days after it went.
// `trashed` (its file is in the trash) goes beside the status: such a document isn't listed,
// counted, found or worked on, and is back with its status, text and card when it is restored.

import { randomUUID } from "node:crypto";
import { and, desc, eq, getTableColumns, inArray, isNotNull, isNull, lt, ne, or, sql, type SQL } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { kbChunks, kbDocumentPeople, kbDocuments, kbNodes, kbPageScans, kbTags } from "@/lib/db/schema";
import { HttpError } from "@/lib/api/http";
import { familyNames } from "@/lib/families/people";
import { cardsOn } from "./card";
import { bumpNodes, type FilesTx } from "./files/changes";
import { type FileInfo, nameOf } from "./input";
import { type Reason, indexingReason, reasonOf } from "./reasons";
import { deleteScanFiles, scanPaths, takeScans } from "./scan-files";

export type DocumentRow = typeof kbDocuments.$inferSelect;

export const STATUSES = ["pending", "ready", "failed", "missing", "excluded"] as const;
export type DocumentStatus = (typeof STATUSES)[number];

/** `reader` of a document whose file no device has read yet. */
export const UNREAD = 0;

/** The card's state (card.ts): pending (waiting for the worker, or for the family's AI to be set
 *  up), ready, failed (`cardError`), none (the document has no text to make one of). */
export const CARD_STATUSES = ["pending", "ready", "failed", "none"] as const;
export type CardStatus = (typeof CARD_STATUSES)[number];

/** A fact of a card: a short statement and the verbatim quote it rests on, found in the chunk
 *  `chunkId` (on `page`). */
export interface KnowledgeFact {
  text: string;
  quote: string;
  chunkId: number;
  page: number;
}

/** A value the document reports (a lab result, a grade, a reading, a figure of a statement …),
 *  every one of them, as the document writes it: what it is (`name`), the value, its unit, the
 *  reference range, the section it is under (`group`), the day it is for when that isn't the
 *  document's own date, a flag or remark beside it (`note`); found in the chunk `chunkId` (on
 *  `page`) together with its name. */
export interface KnowledgeValue {
  name: string;
  value: string;
  unit: string | null;
  range: string | null;
  group: string | null;
  date: string | null;
  note: string | null;
  chunkId: number;
  page: number;
}

/** How long a document whose file is gone is kept (a file put back in time keeps its card). */
export const MISSING_KEEP_MS = 30 * 24 * 60 * 60 * 1000;

/** Most text an upload may carry (UTF-8 bytes of all its pages), and most pages. */
export const MAX_TEXT_BYTES = 2_000_000;
export const MAX_PAGES = 2000;

export interface KnowledgePerson {
  id: string;
  name: string;
  account: boolean;
}

/** A document in a list (no text, no chunks). */
export interface KnowledgeDocumentSummary {
  id: string;
  folderId: string;
  /** The file on the server it is the index entry of (`/knowledge/files/items/{nodeId}`); null for
   *  a file that is only in a folder linked on a device. */
  nodeId: string | null;
  /** The inbox brought the file and no editor has looked at it yet. */
  isNew: boolean;
  /** No device has read the file's text yet (status pending, but not for the worker). */
  unread: boolean;
  path: string;
  name: string;
  tags: string[];
  size: number;
  /** The file's modification time, ms since 1970. */
  mtime: number;
  hash: string;
  pages: number;
  /** The pages (1-based) whose text the family's AI transcribed from a scan of the page. */
  aiPages: number[];
  status: DocumentStatus;
  error: string | null;
  /** Why it couldn't be indexed, as a code (`error` is the sentence). */
  problem: Reason | null;
  cardStatus: CardStatus;
  /** Why the card failed (with `cardStatus` failed). */
  cardError: string | null;
  /** The same as a code; null also for a reason without one. */
  cardProblem: Reason | null;
  summary: string | null;
  /** The card's search words; empty without a card (or with one made before them). */
  keywords: string[];
  docDate: string | null;
  /** Whose it is, in order: the card's person until an editor set them (`peopleEdited`); only those
   *  still in the family. */
  people: KnowledgePerson[];
  /** An editor set `people`: a new card no longer changes them. */
  peopleEdited: boolean;
  /** The first of `people` (for older apps). */
  person: KnowledgePerson | null;
  indexedAt: string | null;
  missingSince: string | null;
  createdAt: string;
  updatedAt: string;
}

export interface KnowledgeChunk {
  id: number;
  seq: number;
  page: number;
  text: string;
}

/** A page scan that isn't done yet (waiting for the family's AI, being read, or failed). */
export interface KnowledgePageScan {
  page: number;
  status: "waiting" | "running" | "failed";
  /** Why it failed (with status failed). */
  error: string | null;
  /** The same as a code; null also for a reason without one. */
  problem: Reason | null;
}

/** A document with its card's facts and values, its chunks and its page scans that aren't done. */
export interface KnowledgeDocument extends KnowledgeDocumentSummary {
  facts: KnowledgeFact[] | null;
  /** Null without a card, or with one made before cards had values. */
  values: KnowledgeValue[] | null;
  chunks: KnowledgeChunk[];
  scans: KnowledgePageScan[];
}

/** The status a document goes back to when its file is listed again (see the top). */
export function restoredStatus(row: Pick<DocumentRow, "indexedAt" | "error">): DocumentStatus {
  return row.indexedAt ? "ready" : row.error ? "failed" : "pending";
}

/** The columns of a missing document whose file is there again: its status back, no longer
 *  gone, and a fresh count of runs when it waits for the worker again. */
export function restoredColumns(row: Pick<DocumentRow, "indexedAt" | "error">) {
  const status = restoredStatus(row);
  return { status, missingSince: null, ...(status === "pending" ? { attempts: 0 } : {}) };
}

/** Whether pages hold any text (not just whitespace). */
export function hasText(pages: readonly unknown[] | null): boolean {
  return (pages ?? []).some((p) => typeof p === "string" && p.trim() !== "");
}

export function parseJsonArray<T = unknown>(raw: string | null): T[] | null {
  if (raw === null) return null;
  try {
    const v = JSON.parse(raw);
    return Array.isArray(v) ? v : null;
  } catch {
    return null;
  }
}

type People = Map<string, KnowledgePerson>;

function peopleOf(db: Db, familyId: string): People {
  return new Map(familyNames(db, familyId).map(({ id, name, account }) => [id, { id, name, account }]));
}

/** Most people a document can have. */
export const MAX_DOCUMENT_PEOPLE = 20;

/** The member ids (an account's or a person's) of each document's people, in order. */
export function documentPeopleIds(db: Pick<Db, "select">, documentIds: readonly string[]): Map<string, string[]> {
  const out = new Map<string, string[]>();
  // In batches: SQLite takes only so many variables.
  const rows = [];
  for (let i = 0; i < documentIds.length; i += 500) {
    rows.push(
      ...db
        .select({ documentId: kbDocumentPeople.documentId, userId: kbDocumentPeople.userId, personId: kbDocumentPeople.personId })
        .from(kbDocumentPeople)
        .where(inArray(kbDocumentPeople.documentId, documentIds.slice(i, i + 500)))
        .orderBy(kbDocumentPeople.documentId, kbDocumentPeople.position)
        .all(),
    );
  }
  for (const r of rows) {
    const id = r.userId ?? r.personId;
    if (!id) continue;
    const list = out.get(r.documentId);
    if (list) list.push(id);
    else out.set(r.documentId, [id]);
  }
  return out;
}

/** The documents that have `memberId` (an account's or a person's id) among their people. */
export function hasPerson(memberId: string): SQL {
  return sql`exists (select 1 from ${kbDocumentPeople} where ${kbDocumentPeople.documentId} = ${kbDocuments.id}
    and (${kbDocumentPeople.userId} = ${memberId} or ${kbDocumentPeople.personId} = ${memberId}))`;
}

/** Files the inbox brought that no editor has looked at yet. */
const NEW_NODE = and(isNotNull(kbNodes.importedAt), isNull(kbNodes.reviewedAt));

/** The documents whose file is *New*. */
export function isNewDocument(): SQL {
  return sql`exists (select 1 from ${kbNodes} where ${kbNodes.id} = ${kbDocuments.nodeId} and ${NEW_NODE})`;
}

/** Which of the rows' files are *New*, by node id. */
function newNodes(db: Pick<Db, "select">, rows: DocumentRow[]): Set<string> {
  const ids = rows.flatMap((r) => (r.nodeId ? [r.nodeId] : []));
  if (!ids.length) return new Set();
  return new Set(db.select({ id: kbNodes.id }).from(kbNodes).where(and(inArray(kbNodes.id, ids), NEW_NODE)).all().map((n) => n.id));
}

function documentDto(db: Db, row: DocumentRow): KnowledgeDocumentSummary {
  return summaryDto(row, peopleOf(db, row.familyId), documentPeopleIds(db, [row.id]), newNodes(db, [row]));
}

function summaryDto(row: DocumentRow, people: People, owners: Map<string, string[]>, fresh: Set<string>): KnowledgeDocumentSummary {
  const own = (owners.get(row.id) ?? []).flatMap((id) => people.get(id) ?? []);
  const cardError = row.cardStatus === "failed" ? row.cardError : null;
  return {
    id: row.id,
    folderId: row.folderId,
    nodeId: row.nodeId,
    isNew: row.nodeId !== null && fresh.has(row.nodeId),
    unread: row.reader === UNREAD,
    path: row.path,
    name: row.name,
    tags: parseJsonArray<string>(row.tags) ?? [],
    size: row.size,
    mtime: row.mtime,
    hash: row.hash,
    pages: row.pages,
    aiPages: (parseJsonArray<unknown>(row.aiPages) ?? []).filter((p): p is number => Number.isSafeInteger(p)),
    status: row.status as DocumentStatus,
    error: row.error,
    problem: indexingReason(row.error),
    cardStatus: (CARD_STATUSES as readonly string[]).includes(row.cardStatus) ? (row.cardStatus as CardStatus) : "pending",
    cardError,
    cardProblem: reasonOf(cardError),
    summary: row.summary,
    keywords: parseJsonArray<string>(row.keywords) ?? [],
    docDate: row.docDate,
    people: own,
    peopleEdited: row.peopleEdited,
    person: own[0] ?? null,
    indexedAt: row.indexedAt?.toISOString() ?? null,
    missingSince: row.missingSince?.toISOString() ?? null,
    createdAt: row.createdAt.toISOString(),
    updatedAt: row.updatedAt.toISOString(),
  };
}

/** A document by id; null for one whose file is in the trash. */
export function getDocumentRow(db: Pick<Db, "select">, familyId: string, id: string): DocumentRow | null {
  return (
    db
      .select()
      .from(kbDocuments)
      .where(and(eq(kbDocuments.familyId, familyId), eq(kbDocuments.id, id), eq(kbDocuments.trashed, false)))
      .get() ?? null
  );
}

function requireDocument(db: Pick<Db, "select">, familyId: string, id: string): DocumentRow {
  const row = getDocumentRow(db, familyId, id);
  if (!row) throw new HttpError(404, "Document not found");
  return row;
}

export function getDocument(db: Db, familyId: string, id: string): KnowledgeDocument {
  const row = requireDocument(db, familyId, id);
  const chunks = db
    .select({ id: kbChunks.id, seq: kbChunks.seq, page: kbChunks.page, text: kbChunks.text })
    .from(kbChunks)
    .where(eq(kbChunks.documentId, id))
    .orderBy(kbChunks.seq)
    .all();
  const scans = db
    .select({ page: kbPageScans.page, status: kbPageScans.status, error: kbPageScans.error })
    .from(kbPageScans)
    .where(and(eq(kbPageScans.documentId, id), ne(kbPageScans.status, "done")))
    .orderBy(kbPageScans.page)
    .all()
    .map((s) => {
      const error = s.status === "failed" ? s.error : null;
      return { page: s.page, status: s.status as KnowledgePageScan["status"], error, problem: reasonOf(error) };
    });
  return {
    ...documentDto(db, row),
    facts: parseJsonArray<KnowledgeFact>(row.facts),
    values: parseJsonArray<KnowledgeValue>(row.values),
    chunks,
    scans,
  };
}

// ---- the list ----

export interface ListOptions {
  /** Name, path or tags contain it (LIKE: case ignored for ASCII only). */
  q?: string | null;
  tag?: string | null;
  /** A subfolder: its documents and those of its subfolders. */
  folder?: string | null;
  /** Whose it is (among its people): a member's id, an account's or a person's. */
  person?: string | null;
  /** One status; without one everything but the excluded. */
  status?: DocumentStatus | null;
  /** Only those whose file is *New* (the inbox brought it, no editor has looked yet). */
  isNew?: boolean;
  cursor?: string | null;
  limit?: number;
}

export const DEFAULT_LIMIT = 50;
export const MAX_LIMIT = 200;

/** `%` and `_` (and the escape itself) match themselves in a LIKE … ESCAPE '\' pattern. */
export function likeEscape(s: string): string {
  return s.replace(/[\\%_]/g, (c) => `\\${c}`);
}

/** The documents under `folder` (a path prefix at a "/"). */
export function inFolder(folder: string): SQL {
  return sql`${kbDocuments.path} like ${`${likeEscape(folder)}/%`} escape '\\'`;
}

/** Documents carrying `tag` among their tags. */
export function hasTag(tag: string): SQL {
  return sql`exists (select 1 from json_each(${kbDocuments.tags}) where json_each.value = ${tag})`;
}

/**
 * The day a document is listed under, as the app shows it: a date the file's name starts with
 * ("2026-03-12_Anna_Befund.pdf": the day it was filed under), else the card's date, else the day
 * the file was last changed (the server's time zone).
 */
const LISTED_DAY = sql<string>`coalesce(
  case when date(substr(${kbDocuments.name}, 1, 10)) = substr(${kbDocuments.name}, 1, 10) then substr(${kbDocuments.name}, 1, 10) end,
  ${kbDocuments.docDate},
  date(${kbDocuments.mtime} / 1000, 'unixepoch', 'localtime'))`;

type Cursor = { day: string; mtime: number; id: string };

/** The position after a list's last document: its day, mtime and id. */
function encodeCursor(c: Cursor): string {
  return Buffer.from(JSON.stringify([c.day, c.mtime, c.id])).toString("base64url");
}

function decodeCursor(raw: string): Cursor {
  try {
    const [day, mtime, id] = JSON.parse(Buffer.from(raw, "base64url").toString("utf8"));
    if (typeof day === "string" && Number.isSafeInteger(mtime) && typeof id === "string") return { day, mtime, id };
  } catch {
    // fall through
  }
  throw new HttpError(400, "cursor is not valid");
}

/** Newest first (the day it is listed under, then the file's modification time, then id), `limit` at a time. */
export function listDocuments(
  db: Db,
  familyId: string,
  opts: ListOptions = {},
): { documents: KnowledgeDocumentSummary[]; nextCursor: string | null } {
  const limit = Math.min(Math.max(opts.limit ?? DEFAULT_LIMIT, 1), MAX_LIMIT);
  const where: (SQL | undefined)[] = [
    eq(kbDocuments.familyId, familyId),
    eq(kbDocuments.trashed, false),
    opts.status ? eq(kbDocuments.status, opts.status) : ne(kbDocuments.status, "excluded"),
  ];
  const q = opts.q?.normalize("NFC").trim();
  if (q) {
    const pattern = `%${likeEscape(q)}%`;
    where.push(
      sql`(${kbDocuments.name} like ${pattern} escape '\\' or ${kbDocuments.path} like ${pattern} escape '\\' or ${kbDocuments.tags} like ${pattern} escape '\\')`,
    );
  }
  if (opts.tag) where.push(hasTag(opts.tag.normalize("NFC")));
  if (opts.folder) where.push(inFolder(opts.folder));
  if (opts.person) where.push(hasPerson(opts.person));
  if (opts.isNew) where.push(isNewDocument());
  if (opts.cursor) {
    const c = decodeCursor(opts.cursor);
    where.push(
      or(
        sql`${LISTED_DAY} < ${c.day}`,
        and(
          sql`${LISTED_DAY} = ${c.day}`,
          or(lt(kbDocuments.mtime, c.mtime), and(eq(kbDocuments.mtime, c.mtime), lt(kbDocuments.id, c.id))),
        ),
      ),
    );
  }
  const rows = db
    .select({ ...getTableColumns(kbDocuments), listedDay: LISTED_DAY })
    .from(kbDocuments)
    .where(and(...where))
    .orderBy(desc(LISTED_DAY), desc(kbDocuments.mtime), desc(kbDocuments.id))
    .limit(limit + 1)
    .all();
  const page = rows.slice(0, limit);
  const people = peopleOf(db, familyId);
  const owners = documentPeopleIds(db, page.map((r) => r.id));
  const fresh = newNodes(db, page);
  const last = page[page.length - 1];
  return {
    documents: page.map((r) => summaryDto(r, people, owners, fresh)),
    nextCursor: rows.length > limit ? encodeCursor({ day: last.listedDay, mtime: last.mtime, id: last.id }) : null,
  };
}

/** The family's tags: those of the documents that aren't excluded or in the trash, with how many
 *  carry each, most used first; then those added to the family's list (`kbTags`) that none of them
 *  carries (case ignored: a used one is listed in its used spelling), with 0. `color`: the tag's on
 *  the list (case ignored, lib/knowledge/tag-colors.ts), only when it has one. */
export function listTags(db: Pick<Db, "all" | "select">, familyId: string): { tag: string; count: number; color?: string }[] {
  const used = db.all<{ tag: string; count: number }>(sql`
    select json_each.value as tag, count(*) as count
    from ${kbDocuments}, json_each(${kbDocuments.tags})
    where ${kbDocuments.familyId} = ${familyId} and ${kbDocuments.status} != 'excluded' and ${kbDocuments.trashed} = 0
    group by json_each.value
    order by count desc, tag`);
  const keys = new Set(used.map((t) => t.tag.toLowerCase()));
  const listed = db
    .select({ tag: kbTags.name, key: kbTags.nameKey, color: kbTags.color })
    .from(kbTags)
    .where(eq(kbTags.familyId, familyId))
    .orderBy(kbTags.name)
    .all();
  const colors = new Map(listed.filter((t) => t.color).map((t) => [t.key, t.color!]));
  const withColor = (t: { tag: string; count: number }) => {
    const color = colors.get(t.tag.toLowerCase());
    return color ? { ...t, color } : t;
  };
  const unused = listed.filter((t) => !keys.has(t.tag.toLowerCase())).map((t) => ({ tag: t.tag, count: 0 }));
  return [...used, ...unused].map(withColor);
}

/** How many documents of linked folders (no file on the server, so their tags are the device's
 *  Finder tags) carry `tag`: listed ones only (not excluded, not in the trash). */
export function countLinkedWithTag(db: Pick<Db, "select">, familyId: string, tag: string): number {
  return (
    db
      .select({ n: sql<number>`count(*)` })
      .from(kbDocuments)
      .where(
        and(
          eq(kbDocuments.familyId, familyId),
          isNull(kbDocuments.nodeId),
          eq(kbDocuments.trashed, false),
          ne(kbDocuments.status, "excluded"),
          hasTag(tag),
        ),
      )
      .get()?.n ?? 0
  );
}

/** How many of the family's documents have each status, and how many chunks the index holds. */
export function countDocuments(db: Db, familyId: string): { counts: Record<DocumentStatus, number>; chunks: number } {
  const counts = Object.fromEntries(STATUSES.map((s) => [s, 0])) as Record<DocumentStatus, number>;
  const rows = db
    .select({ status: kbDocuments.status, n: sql<number>`count(*)` })
    .from(kbDocuments)
    .where(and(eq(kbDocuments.familyId, familyId), eq(kbDocuments.trashed, false)))
    .groupBy(kbDocuments.status)
    .all();
  for (const { status, n } of rows) if (status in counts) counts[status as DocumentStatus] = n;
  const chunks =
    db
      .select({ n: sql<number>`count(*)` })
      .from(kbChunks)
      .innerJoin(kbDocuments, eq(kbDocuments.id, kbChunks.documentId))
      .where(and(eq(kbChunks.familyId, familyId), eq(kbDocuments.trashed, false)))
      .get()?.n ?? 0;
  return { counts, chunks };
}

// ---- changes ----

/** What an upload carries: the file's details and its text by page; `reread`: the user asked
 *  for the file to be read again (its text replaces the stored one whenever it differs);
 *  `scansChecked`: the device read the file with the family's AI scans on (it sends its pages
 *  as page scans), so the manifest needn't ask for the file again for that. */
export interface UploadInput extends FileInfo {
  pages: string[];
  reread?: boolean;
  scansChecked?: boolean;
  /** The pages are the file's name, folders and tags, until a device that reads it sends its text. */
  byName?: boolean;
}

/** Pages of text: a list of strings, NFC, at most MAX_PAGES and MAX_TEXT_BYTES in all (413). */
export function cleanPages(v: unknown): string[] {
  if (!Array.isArray(v) || v.some((p) => typeof p !== "string")) {
    throw new HttpError(400, "pages must be a list of strings");
  }
  if (v.length > MAX_PAGES) throw new HttpError(413, `Too many pages (max. ${MAX_PAGES})`);
  const pages = (v as string[]).map((p) => p.normalize("NFC"));
  const bytes = pages.reduce((n, p) => n + Buffer.byteLength(p, "utf8"), 0);
  if (bytes > MAX_TEXT_BYTES) throw new HttpError(413, `The text is too long (max. ${MAX_TEXT_BYTES / 1_000_000} MB)`);
  return pages;
}

/** Db or a transaction of it. */
export type Tx = Pick<Db, "insert" | "update" | "delete" | "select">;

export function deleteChunks(db: Tx, documentId: string): void {
  db.delete(kbChunks).where(eq(kbChunks.documentId, documentId)).run();
}

/** A card made again: none yet, waiting for the worker (card-runner.ts), without its lease. Its
 *  person goes, and with it the document's people unless an editor set them (the trigger of
 *  migration 0050). */
export const CARD_RESET = {
  summary: null,
  facts: null,
  keywords: null,
  values: null,
  docDate: null,
  personUserId: null,
  personPersonId: null,
  cardStatus: "pending",
  cardRunToken: null,
  cardRunUntil: null,
  cardAttempts: 0,
  cardRetries: 0,
  cardError: null,
} as const;

/** A card written again: waiting for the worker, the earlier one showing until then. */
const CARD_REWRITE = {
  cardStatus: "pending",
  cardError: null,
  cardAttempts: 0,
  cardRetries: 0,
  cardRunToken: null,
  cardRunUntil: null,
} as const;

/** What a document's columns become with new text: waiting for the worker, without the old
 *  text's error, card and lease. */
export function freshText(input: UploadInput) {
  return {
    hash: input.hash,
    size: input.size,
    mtime: input.mtime,
    tags: JSON.stringify(input.tags),
    pages: input.pages.length,
    text: JSON.stringify(input.pages),
    reader: input.reader,
    aiPages: "[]",
    scansChecked: input.scansChecked === true,
    byName: input.byName === true,
    error: null,
    ...CARD_RESET,
    indexedAt: null,
    runToken: null,
    runUntil: null,
    attempts: 0,
  };
}

/**
 * Stores the text the app read from a file of a linked folder (PUT /knowledge/documents), by
 * folder + path: a new document, or `storeText` into the one there. A file the server has itself
 * (same hash, a document with a node) is left as it is: its text comes by PUT
 * /knowledge/files/items/{id}/text, and an older app's upload mustn't make a second document of it.
 */
export function uploadDocument(
  db: Db,
  familyId: string,
  folderId: string,
  input: UploadInput,
  now: Date,
): { id: string; status: DocumentStatus; created: boolean } {
  let dropped: string[] = [];
  // Immediate: read, then written (see applyManifest).
  const result = db.transaction(
    (tx) => {
      const row = tx
        .select()
        .from(kbDocuments)
        .where(and(eq(kbDocuments.folderId, folderId), eq(kbDocuments.path, input.path), isNull(kbDocuments.nodeId)))
        .get();
      if (!row) {
        const own = tx
          .select({ id: kbDocuments.id, status: kbDocuments.status })
          .from(kbDocuments)
          .where(and(eq(kbDocuments.familyId, familyId), eq(kbDocuments.hash, input.hash), isNotNull(kbDocuments.nodeId)))
          .limit(1)
          .get();
        if (own) return { id: own.id, status: own.status as DocumentStatus, created: false };
        const id = randomUUID();
        tx.insert(kbDocuments)
          .values({ id, familyId, folderId, path: input.path, name: nameOf(input.path), ...freshText(input), status: "pending", createdAt: now, updatedAt: now })
          .run();
        return { id, status: "pending" as const, created: true };
      }
      const stored = storeText(tx, row, input, now);
      dropped = stored.dropped;
      return { id: row.id, status: stored.status, created: false };
    },
    { behavior: "immediate" },
  );
  deleteScanFiles(dropped);
  return result;
}

/**
 * The text a device read from a document's file, put into its row (in an immediate transaction);
 * `dropped`: page scans whose files the caller deletes after it.
 * The same file again (same hash) changes nothing but its tags, size and time while it is
 * pending, ready or excluded: an upload is idempotent. With the very text stored, a newer
 * `reader` is noted too (the card stays), and `scansChecked` once given stays. A missing one is back (its status as it was, see the
 * top). New text (another hash, a failed document, text for a document stored without any: a
 * device that reads more than the one before, or other text from a newer reader or read again on
 * request, `reread`) replaces the old: the chunks go at once (a changed file must not be found by
 * its old words), the card too, the page scans and the pages the AI transcribed, and the document
 * waits for the worker. An excluded document keeps its status (its new text is there for when it
 * is let back in). A name standing in for the text (`byName`) never replaces real text, and any real
 * text replaces it.
 */
export function storeText(tx: Tx, row: DocumentRow, input: UploadInput, now: Date): { status: DocumentStatus; dropped: string[] } {
  const moreText = hasText(input.pages) && !hasText(parseJsonArray(row.text));
  const sameFile = row.hash === input.hash && row.status !== "failed";
  const sameText = sameFile && samePages(parseJsonArray(row.text), input.pages);
  // A name standing in never replaces real text, real text always replaces a name.
  if (sameFile && input.byName === true && !row.byName && hasText(parseJsonArray(row.text))) {
    return { status: keepText(tx, row, input, false, now), dropped: [] };
  }
  const betterText = moreText || input.reader > row.reader || input.reread === true || (row.byName && input.byName !== true);
  if (sameFile && (sameText || !betterText)) return { status: keepText(tx, row, input, sameText, now), dropped: [] };
  return replaceText(tx, row, input, now);
}

/** The same file again: the stored text stays, only what is known of the file follows; the status after it. */
function keepText(tx: Tx, row: DocumentRow, input: UploadInput, sameText: boolean, now: Date): DocumentStatus {
  const restored = row.status === "missing" ? restoredColumns(row) : { missingSince: null };
  const next = "status" in restored ? restored.status : (row.status as DocumentStatus);
  // Read again on request with the very text: its card is written anew (the earlier one
  // shows until then), unless its pages follow as images, whose transcriptions reset it.
  const rewrite =
    input.reread === true && sameText && next === "ready" && input.scansChecked !== true &&
    (row.cardStatus === "ready" || row.cardStatus === "failed") && cardsOn(tx, row.familyId);
  tx.update(kbDocuments)
    .set({
      ...(rewrite ? CARD_REWRITE : {}),
      tags: JSON.stringify(input.tags),
      size: input.size,
      mtime: input.mtime,
      ...(sameText ? { reader: Math.max(row.reader, input.reader) } : {}),
      // Judged once, judged: a device without the AI scans doesn't undo it.
      scansChecked: row.scansChecked || input.scansChecked === true,
      ...restored,
      updatedAt: now,
    })
    .where(eq(kbDocuments.id, row.id))
    .run();
  return next;
}

/** A document's text replaced by `input`'s, whatever it was: its chunks, card and page scans go,
 *  it waits for the worker (or, with `reader` UNREAD, for a device), or stays excluded. */
export function replaceText(tx: Tx, row: Pick<DocumentRow, "id" | "status">, input: UploadInput, now: Date): { status: DocumentStatus; dropped: string[] } {
  const status: DocumentStatus = row.status === "excluded" ? "excluded" : "pending";
  deleteChunks(tx, row.id);
  const dropped = takeScans(tx, eq(kbPageScans.documentId, row.id));
  tx.update(kbDocuments)
    .set({ ...freshText(input), status, missingSince: null, updatedAt: now })
    .where(eq(kbDocuments.id, row.id))
    .run();
  return { status, dropped };
}

/** Whether stored pages are exactly these pages. */
function samePages(stored: unknown[] | null, pages: string[]): boolean {
  return !!stored && stored.length === pages.length && stored.every((p, i) => p === pages[i]);
}

/** Changes a document in an immediate transaction (404 for an unknown one); answers with it as it is after that. */
function changeDocument(db: Db, familyId: string, id: string, change: (tx: FilesTx, row: DocumentRow) => void): KnowledgeDocumentSummary {
  db.transaction((tx) => change(tx, requireDocument(tx, familyId, id)), { behavior: "immediate" });
  return documentDto(db, requireDocument(db, familyId, id));
}

/** Asks the worker to read the document's text again. Its chunks stay until it has, and so it
 *  stays searchable meanwhile (the search takes pending documents' chunks too); the card is made
 *  again after it. */
export function reindexDocument(db: Db, familyId: string, id: string, now: Date): KnowledgeDocumentSummary {
  return changeDocument(db, familyId, id, (tx, row) => {
    if (row.status === "excluded") throw new HttpError(409, "The document is excluded");
    if (row.status === "missing") throw new HttpError(409, "The document's file is missing");
    tx.update(kbDocuments)
      .set({ status: "pending", error: null, indexedAt: null, runToken: null, runUntil: null, attempts: 0, ...CARD_RESET, updatedAt: now })
      .where(eq(kbDocuments.id, id))
      .run();
  });
}

/** Keeps a document out of the index (its chunks go) or lets it back in: pending (the worker
 *  reads its stored text again, then makes a new card), or missing while its file is gone. */
export function setExcluded(db: Db, familyId: string, id: string, excluded: boolean, now: Date): KnowledgeDocumentSummary {
  return changeDocument(db, familyId, id, (tx, row) => {
    const isExcluded = row.status === "excluded";
    if (excluded && !isExcluded) {
      deleteChunks(tx, id);
      tx.update(kbDocuments)
        .set({ status: "excluded", error: null, indexedAt: null, runToken: null, runUntil: null, cardRunToken: null, cardRunUntil: null, updatedAt: now })
        .where(eq(kbDocuments.id, id))
        .run();
    } else if (!excluded && isExcluded) {
      tx.update(kbDocuments)
        .set({ status: row.missingSince ? "missing" : "pending", attempts: 0, ...CARD_RESET, updatedAt: now })
        .where(eq(kbDocuments.id, id))
        .run();
    }
    // Its file on the server goes from the viewers' view, or is back in it.
    if (row.nodeId && excluded !== isExcluded) bumpNodes(tx, familyId, [row.nodeId], now);
  });
}

/** Whose a document is, as an editor sets it (PATCH /knowledge/documents/{id} `people`): member ids
 *  (an account's of the family or a person's), in order, duplicates dropped; 400 for anything
 *  else, an unknown id or more than MAX_DOCUMENT_PEOPLE. */
export function cleanPeople(db: Db, familyId: string, v: unknown): string[] {
  if (!Array.isArray(v) || v.some((p) => typeof p !== "string")) throw new HttpError(400, "people must be a list of member ids");
  const ids = [...new Set(v as string[])];
  if (ids.length > MAX_DOCUMENT_PEOPLE) throw new HttpError(400, `people: at most ${MAX_DOCUMENT_PEOPLE}`);
  const members = peopleOf(db, familyId);
  if (ids.some((id) => !members.has(id))) throw new HttpError(400, "Unknown member");
  return ids;
}

/** Sets whose a document is (`people`: cleaned by cleanPeople): from now on the card's person no
 *  longer changes them (`edited` false: it does again, the assistant's undo of people the card had
 *  given). A linked folder's document too. Inside a transaction given as `db` too (a savepoint). */
export function setDocumentPeople(db: Db, familyId: string, id: string, people: string[], now: Date, edited = true): KnowledgeDocumentSummary {
  const accounts = new Set([...peopleOf(db, familyId).values()].filter((p) => p.account).map((p) => p.id));
  return changeDocument(db, familyId, id, (tx) => {
    // The same people again: their rows stay (each written row tells the devices of the file).
    const same = (documentPeopleIds(tx, [id]).get(id) ?? []).join() === people.join();
    if (!same) tx.delete(kbDocumentPeople).where(eq(kbDocumentPeople.documentId, id)).run();
    if (people.length && !same) {
      tx.insert(kbDocumentPeople)
        .values(
          people.map((member, position) =>
            accounts.has(member) ? { documentId: id, userId: member, position } : { documentId: id, personId: member, position },
          ),
        )
        .run();
    }
    tx.update(kbDocuments).set({ peopleEdited: edited, updatedAt: now }).where(eq(kbDocuments.id, id)).run();
  });
}

/** Makes a ready document's card again (POST …/{id}/card): emptied, waiting for the worker.
 *  409 for a document that isn't ready or has no text. */
export function remakeCard(db: Db, familyId: string, id: string, now: Date): KnowledgeDocumentSummary {
  return changeDocument(db, familyId, id, (tx, row) => {
    if (row.status !== "ready") throw new HttpError(409, "The document isn't ready");
    const chunk = tx.select({ id: kbChunks.id }).from(kbChunks).where(eq(kbChunks.documentId, id)).limit(1).get();
    if (!chunk) throw new HttpError(409, "The document has no text");
    tx.update(kbDocuments).set({ ...CARD_RESET, updatedAt: now }).where(eq(kbDocuments.id, id)).run();
  });
}

/** The family's cards: made (`ready`; `outdated` of them made before cards had keywords or values), waiting
 *  for the worker (`pending`; `rewriting` of them still showing their earlier card) and failed;
 *  of ready documents only (the others' cards don't count). */
export interface CardCounts {
  ready: number;
  outdated: number;
  pending: number;
  rewriting: number;
  failed: number;
}

export function countCards(db: Pick<Db, "select">, familyId: string): CardCounts {
  const row = db
    .select({
      ready: sql<number>`coalesce(sum(${kbDocuments.cardStatus} = 'ready'), 0)`,
      outdated: sql<number>`coalesce(sum(${kbDocuments.cardStatus} = 'ready' and (${kbDocuments.keywords} is null or ${kbDocuments.values} is null)), 0)`,
      pending: sql<number>`coalesce(sum(${kbDocuments.cardStatus} = 'pending'), 0)`,
      rewriting: sql<number>`coalesce(sum(${kbDocuments.cardStatus} = 'pending' and ${kbDocuments.summary} is not null), 0)`,
      failed: sql<number>`coalesce(sum(${kbDocuments.cardStatus} = 'failed'), 0)`,
    })
    .from(kbDocuments)
    .where(and(eq(kbDocuments.familyId, familyId), eq(kbDocuments.status, "ready"), eq(kbDocuments.trashed, false)))
    .get();
  return row ?? { ready: 0, outdated: 0, pending: 0, rewriting: 0, failed: 0 };
}

/** How many documents the worker still has to finish (GET /knowledge/status `working`, the
 *  settings' one progress bar with the device's own uploads): pending ones with text a device read
 *  (it reads that),
 *  ready ones with page scans it will transcribe (`scans`: it reads them at all; not forced ones
 *  only while `aiScans`), and, with `cards` (cards are written), ready ones whose card waits. */
export function countWorking(
  db: Pick<Db, "select">,
  familyId: string,
  { cards, scans, aiScans }: { cards: boolean; scans: boolean; aiScans: boolean },
): number {
  const forcedOnly = aiScans ? sql`` : sql` and ${kbPageScans.forced} = 1`;
  const openScan = scans
    ? sql`exists (select 1 from ${kbPageScans} where ${kbPageScans.documentId} = ${kbDocuments.id} and ${kbPageScans.status} in ('waiting', 'running')${forcedOnly})`
    : sql`0`;
  const cardWaits = cards ? sql`${kbDocuments.cardStatus} = 'pending'` : sql`0`;
  const row = db
    .select({
      n: sql<number>`coalesce(sum((${kbDocuments.status} = 'pending' and ${kbDocuments.reader} > ${UNREAD}) or (${kbDocuments.status} = 'ready' and (${cardWaits} or ${openScan}))), 0)`,
    })
    .from(kbDocuments)
    .where(and(eq(kbDocuments.familyId, familyId), eq(kbDocuments.trashed, false)))
    .get();
  return row?.n ?? 0;
}

/** Has the worker write the family's cards again (POST /knowledge/cards): those made before cards
 *  had keywords or values and the failed ones, or with `all` every one of a ready document. A card keeps
 *  showing until its new one is written (the worker takes new documents' cards first). The number
 *  of cards waiting for it. */
export function rewriteCards(db: Db, familyId: string, { all }: { all: boolean }, now: Date): number {
  const which = all
    ? inArray(kbDocuments.cardStatus, ["ready", "failed"])
    : or(
        and(eq(kbDocuments.cardStatus, "ready"), or(isNull(kbDocuments.keywords), isNull(kbDocuments.values))),
        eq(kbDocuments.cardStatus, "failed"),
      );
  return db
    .update(kbDocuments)
    .set({ ...CARD_REWRITE, updatedAt: now })
    .where(and(eq(kbDocuments.familyId, familyId), eq(kbDocuments.status, "ready"), eq(kbDocuments.trashed, false), which))
    .run().changes;
}

/** The family's failed cards wait for the worker again (its AI settings changed: maybe fixed). */
export function retryFailedCards(db: Pick<Db, "update">, familyId: string): number {
  return db
    .update(kbDocuments)
    .set({ cardStatus: "pending", cardError: null, cardAttempts: 0, cardRetries: 0, cardRunToken: null, cardRunUntil: null })
    .where(and(eq(kbDocuments.familyId, familyId), eq(kbDocuments.cardStatus, "failed")))
    .run().changes;
}

/** Deletes the documents whose file has been gone for MISSING_KEEP_MS (maintenance); those of
 *  files on the server go with the file (lib/knowledge/files/cleanup.ts). */
export function pruneMissingDocuments(db: Db, now: Date): number {
  const before = new Date(now.getTime() - MISSING_KEEP_MS);
  const gone = and(
    isNull(kbDocuments.nodeId),
    inArray(kbDocuments.status, ["missing", "excluded"]),
    isNotNull(kbDocuments.missingSince),
    lt(kbDocuments.missingSince, before),
  );
  const { paths, changes } = db.transaction(
    (tx) => {
      // Their page scans go by the cascade; their files after.
      const ids = tx.select({ id: kbDocuments.id }).from(kbDocuments).where(gone);
      const paths = scanPaths(tx, inArray(kbPageScans.documentId, ids));
      return { paths, changes: tx.delete(kbDocuments).where(gone).run().changes };
    },
    { behavior: "immediate" },
  );
  deleteScanFiles(paths);
  return changes;
}
