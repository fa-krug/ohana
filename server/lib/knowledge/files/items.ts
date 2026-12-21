// The family's files as the API gives them: items, the files (the root's children), the trash, what
// changed since an anchor. Viewers don't see files an editor left out (their document is `excluded`): not
// in any list, 404 by id, and in the changes as if deleted.

import { and, asc, count, desc, eq, gt, isNotNull, isNull, ne, notExists, or, sql, sum, type SQL } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { kbDocuments, kbFilesState, kbNodes, kbNodeTombstones, kbVersions } from "@/lib/db/schema";
import { HttpError } from "@/lib/api/http";
import { familyNames } from "@/lib/families/people";
import { type TagColor, colorsFor, tagColorsOf } from "../tag-colors";
import { documentPeopleIds, parseJsonArray, UNREAD } from "../documents";
import { hasBlob } from "./blobs";
import { entriesOf, entryOf, unreadFiles } from "./entries";
import { nameKey } from "./names";
import { type NodeRow, pathOf, requireNode, rootOf } from "./tree";

export interface FileItem {
  id: string;
  /** The root's id (every file is in it); null for the root itself. */
  parentId: string | null;
  /** "folder" only for the root: there are no other folders (any more). */
  kind: "folder" | "file";
  /** "" for the root. */
  name: string;
  /** The name ("" for the root): kept for older apps, which knew folders. */
  path: string;
  /** SHA-256 of the contents; null for the root. */
  hash: string | null;
  size: number;
  /** ms since 1970. */
  mtime: number;
  createdAt: string;
  tags: string[];
  /** The colors of those of `tags` that have one (the family's, lib/knowledge/tag-colors.ts): tag →
   *  Finder's color name. Only when there are any. */
  tagColors?: Record<string, TagColor>;
  /** Whose it is: its document's people in order, by the family's name for them (Finder shows them as
   *  tags beside `tags`); [] for the root and a file without a document. */
  people: FilePerson[];
  /** In the trash. */
  trashed: boolean;
  /** When it was put in the trash. */
  trashedAt: string | null;
  /** Its own id in the trash, null outside it (older apps knew folders that took files along). */
  trashedWith: string | null;
  isNew: boolean;
  documentId: string | null;
  /** An editor left it out of the knowledge base (only editors ever see true). */
  excluded: boolean;
  canEdit: boolean;
  /** Changes with anything above; `hash` is the version of the contents. */
  version: string;
}

export interface FilePerson {
  /** The member's id: an account's or a person's. */
  id: string;
  name: string;
}

/** Who looks: `edit` sees and changes everything, a viewer reads what isn't left out. */
export interface Viewer {
  canEdit: boolean;
}

export const DEFAULT_PAGE = 200;
export const MAX_PAGE = 1000;

export const isNewNode = (n: Pick<NodeRow, "importedAt" | "reviewedAt">) => n.importedAt !== null && n.reviewedAt === null;

export function itemsOf(db: Db, nodes: NodeRow[], viewer: Viewer): FileItem[] {
  const entries = entriesOf(db, nodes.filter((n) => n.kind === "file").map((n) => n.id));
  const people = peopleOfEntries(db, nodes[0]?.familyId, [...entries.values()].map((e) => e.documentId));
  const colors = nodes.length ? tagColorsOf(db, nodes[0].familyId) : new Map<string, TagColor>();
  return nodes.map((n) => {
    const entry = entries.get(n.id);
    const tags = parseJsonArray<string>(n.tags) ?? [];
    const tagColors = colors.size ? colorsFor(colors, tags) : {};
    return {
      id: n.id,
      parentId: n.parentId,
      kind: n.kind as FileItem["kind"],
      name: n.name,
      path: pathOf(n),
      hash: n.hash,
      size: n.size,
      mtime: n.mtime,
      createdAt: n.createdAt.toISOString(),
      tags,
      ...(Object.keys(tagColors).length ? { tagColors } : {}),
      people: (entry && people.get(entry.documentId)) || [],
      trashed: n.trashedWith !== null,
      trashedAt: n.trashedAt?.toISOString() ?? null,
      trashedWith: n.trashedWith,
      isNew: isNewNode(n),
      documentId: entry?.documentId ?? null,
      excluded: entry?.excluded ?? false,
      canEdit: viewer.canEdit,
      version: String(n.change),
    };
  });
}

/** Each document's people with their names; members who aren't in the family (any more) left out.
 *  The nodes of one call are one family's. */
function peopleOfEntries(db: Db, familyId: string | undefined, documentIds: string[]): Map<string, FilePerson[]> {
  const ids = documentPeopleIds(db, documentIds);
  if (!familyId || !ids.size) return new Map();
  const names = new Map(familyNames(db, familyId).map(({ id, name }) => [id, name]));
  return new Map(
    [...ids].map(([documentId, members]) => [documentId, members.flatMap((id) => (names.has(id) ? [{ id, name: names.get(id)! }] : []))]),
  );
}

export const itemOf = (db: Db, node: NodeRow, viewer: Viewer): FileItem => itemsOf(db, [node], viewer)[0];

/** Nodes that aren't left out. */
function notExcluded(db: Pick<Db, "select">): SQL {
  return notExists(
    db.select({ one: sql`1` }).from(kbDocuments).where(and(eq(kbDocuments.nodeId, kbNodes.id), eq(kbDocuments.status, "excluded"))),
  );
}

const visible = (db: Pick<Db, "select">, viewer: Viewer) => (viewer.canEdit ? undefined : notExcluded(db));

/** A node as this member may see it; 404 else. */
export function visibleNode(db: Db, familyId: string, id: string, viewer: Viewer): NodeRow {
  const node = requireNode(db, familyId, id);
  if (!viewer.canEdit && node.kind === "file" && entryOf(db, node.id)?.status === "excluded") throw new HttpError(404, "File not found");
  return node;
}

// ---- pages ----

const encode = (v: unknown) => Buffer.from(JSON.stringify(v)).toString("base64url");

function decodeCursor<A extends "string" | "number">(raw: string | null, first: A): [A extends "string" ? string : number, string] | null {
  if (!raw) return null;
  try {
    const v = JSON.parse(Buffer.from(raw, "base64url").toString("utf8"));
    if (Array.isArray(v) && v.length === 2 && typeof v[0] === first && typeof v[1] === "string") return v as never;
  } catch {
    // fall through
  }
  throw new HttpError(400, "cursor is not valid");
}

export interface Page {
  cursor: string | null;
  limit: number;
}

export interface ItemPage {
  items: FileItem[];
  nextCursor: string | null;
}

function pageOf(db: Db, rows: NodeRow[], limit: number, viewer: Viewer, position: (n: NodeRow) => unknown): ItemPage {
  const shown = rows.slice(0, limit);
  return {
    items: itemsOf(db, shown, viewer),
    nextCursor: rows.length > limit ? encode([position(shown[shown.length - 1]), shown[shown.length - 1].id]) : null,
  };
}

/** The files outside the trash (the root's children), by name. Of a file: 400. */
export function childrenOf(db: Db, familyId: string, id: string, viewer: Viewer, page: Page): ItemPage {
  const root = visibleNode(db, familyId, id, viewer);
  if (root.kind !== "folder") throw new HttpError(400, "This isn't a folder");
  const after = decodeCursor(page.cursor, "string");
  const rows = db
    .select()
    .from(kbNodes)
    .where(
      and(
        eq(kbNodes.parentId, root.id),
        isNull(kbNodes.trashedWith),
        visible(db, viewer),
        after ? or(gt(kbNodes.nameKey, after[0]), and(eq(kbNodes.nameKey, after[0]), gt(kbNodes.id, after[1]))) : undefined,
      ),
    )
    .orderBy(asc(kbNodes.nameKey), asc(kbNodes.id))
    .limit(page.limit + 1)
    .all();
  return pageOf(db, rows, page.limit, viewer, (n) => n.nameKey);
}

/** What was put in the trash, the latest first. */
export function trashOf(db: Db, familyId: string, viewer: Viewer, page: Page): ItemPage {
  const after = decodeCursor(page.cursor, "number");
  const rows = db
    .select()
    .from(kbNodes)
    .where(
      and(
        eq(kbNodes.familyId, familyId),
        isNotNull(kbNodes.trashedAt),
        visible(db, viewer),
        after
          ? or(
              sql`${kbNodes.trashedAt} < ${after[0]}`,
              and(sql`${kbNodes.trashedAt} = ${after[0]}`, sql`${kbNodes.id} < ${after[1]}`),
            )
          : undefined,
      ),
    )
    .orderBy(desc(kbNodes.trashedAt), desc(kbNodes.id))
    .limit(page.limit + 1)
    .all();
  return pageOf(db, rows, page.limit, viewer, (n) => n.trashedAt!.getTime());
}

/** The files a device should read; never left out ones. */
export function unreadOf(db: Db, familyId: string, viewer: Viewer, page: Page & { reader: number; reads: string[] }): ItemPage {
  const after = decodeCursor(page.cursor, "number");
  const rows = unreadFiles(db, familyId, {
    reader: page.reader,
    reads: page.reads,
    limit: page.limit + 1,
    after: after ? { createdAt: after[0], id: after[1] } : null,
  });
  return pageOf(db, rows, page.limit, viewer, (n) => n.createdAt.getTime());
}

/** An untrashed file with these contents (the oldest of several). */
export function fileWithHash(tx: Pick<Db, "select">, familyId: string, hash: string, where?: SQL): NodeRow | null {
  return (
    tx
      .select()
      .from(kbNodes)
      .where(and(eq(kbNodes.familyId, familyId), eq(kbNodes.hash, hash), isNull(kbNodes.trashedWith), where))
      .orderBy(asc(kbNodes.createdAt), asc(kbNodes.id))
      .limit(1)
      .get() ?? null
  );
}

/** Files outside the trash and not left out whose name holds `name` (case ignored), that have the
 *  tag `tag` (case ignored for A–Z), or only the *New* ones; by name, with how many there are. */
export function findFiles(
  db: Db,
  familyId: string,
  opts: { name?: string | null; tag?: string | null; isNew?: boolean; limit: number },
  viewer: Viewer,
): { items: FileItem[]; total: number } {
  const where = and(
    eq(kbNodes.familyId, familyId),
    isNotNull(kbNodes.parentId),
    isNull(kbNodes.trashedWith),
    notExcluded(db),
    opts.name ? sql`instr(${kbNodes.nameKey}, ${nameKey(opts.name)}) > 0` : undefined,
    opts.tag
      ? sql`exists (select 1 from json_each(${kbNodes.tags}) t where t.value = ${opts.tag} or lower(t.value) = lower(${opts.tag}))`
      : undefined,
    opts.isNew ? and(isNotNull(kbNodes.importedAt), isNull(kbNodes.reviewedAt)) : undefined,
  );
  const rows = db.select().from(kbNodes).where(where).orderBy(asc(kbNodes.nameKey), asc(kbNodes.id)).limit(opts.limit).all();
  return { items: itemsOf(db, rows, viewer), total: db.select({ n: count() }).from(kbNodes).where(where).get()?.n ?? 0 };
}

/** The file with these contents; 404 also when they aren't whole on the disk (any more): then they
 *  need sending, which puts them back. */
export function lookup(db: Db, familyId: string, hash: string, viewer: Viewer): FileItem {
  const node = fileWithHash(db, familyId, hash, visible(db, viewer));
  if (!node || !hasBlob(familyId, hash, node.size)) throw new HttpError(404, "File not found");
  return itemOf(db, node, viewer);
}

// ---- earlier versions ----

export interface FileVersion {
  hash: string;
  size: number;
  mtime: number;
  /** When these contents came (an upload, a change, a restore); null when that isn't known. */
  writtenAt: string | null;
  /** Who brought them, by the family's name for them; null when that isn't known or they aren't in
   *  the family (any more). */
  author: { id: string; name: string } | null;
  /** When others took their place; null for the contents the file has. */
  replacedAt: string | null;
}

/** The contents a file has, and those it had before, the latest first. */
export function versionsOf(db: Db, familyId: string, id: string, viewer: Viewer): { current: FileVersion; versions: FileVersion[] } {
  const node = visibleNode(db, familyId, id, viewer);
  if (node.kind !== "file") throw new HttpError(400, "The top has no versions");
  const authors = new Map(familyNames(db, familyId).map(({ id, name }) => [id, { id, name }]));
  const out = (v: Pick<NodeRow, "size" | "mtime" | "writtenAt" | "writtenById">, hash: string, replacedAt: Date | null): FileVersion => ({
    hash,
    size: v.size,
    mtime: v.mtime,
    writtenAt: v.writtenAt?.toISOString() ?? null,
    author: (v.writtenById && authors.get(v.writtenById)) || null,
    replacedAt: replacedAt?.toISOString() ?? null,
  });
  const earlier = db.select().from(kbVersions).where(eq(kbVersions.nodeId, node.id)).orderBy(desc(kbVersions.replacedAt), kbVersions.hash).all();
  return { current: out(node, node.hash!, null), versions: earlier.map((v) => out(v, v.hash, v.replacedAt)) };
}

// ---- changes ----

interface Anchor {
  epoch: string;
  change: number;
  canEdit: boolean;
}

/** Opaque to the app: the epoch, the counter, and whether it was an editor's (viewers see less,
 *  so someone whose role changed starts over). */
const encodeAnchor = (a: Anchor) => encode([a.epoch, a.change, a.canEdit ? "e" : "v"]);

function decodeAnchor(raw: string): Anchor | null {
  try {
    const [epoch, change, role] = JSON.parse(Buffer.from(raw, "base64url").toString("utf8"));
    if (typeof epoch === "string" && Number.isSafeInteger(change) && change >= 0) return { epoch, change, canEdit: role === "e" };
  } catch {
    // fall through
  }
  return null;
}

function stateOf(tx: Pick<Db, "select">, familyId: string) {
  rootOf(tx, familyId);
  return tx.select().from(kbFilesState).where(eq(kbFilesState.familyId, familyId)).get()!;
}

export function anchorOf(db: Db, familyId: string, viewer: Viewer): string {
  const { epoch, change } = stateOf(db, familyId);
  return encodeAnchor({ epoch, change, canEdit: viewer.canEdit });
}

export interface Changes {
  items: FileItem[];
  /** Nodes deleted for good (and, for viewers, left out), by id. */
  deleted: string[];
  /** Where the next request goes on. */
  anchor: string;
  more: boolean;
}

/**
 * What changed after `since`, in the order it did, `limit` nodes at a time. A node that changes
 * again while a device reads page after page only moves to the end: it comes (again) with a later
 * page or the next request, never gets lost. 410 for an anchor this can't go on from: another
 * epoch or role, from before the tombstones that are left, or ahead of the counter.
 */
export function changesSince(db: Db, familyId: string, since: string, viewer: Viewer, limit: number): Changes {
  rootOf(db, familyId); // made outside the transaction, which then only reads
  // One read transaction: the rows and the counter belong together.
  return db.transaction((tx) => {
    const state = stateOf(tx, familyId);
    const anchor = decodeAnchor(since);
    if (
      !anchor ||
      anchor.epoch !== state.epoch ||
      anchor.canEdit !== viewer.canEdit ||
      anchor.change < state.prunedChange ||
      anchor.change > state.change
    ) {
      throw new HttpError(410, "The files have to be read anew");
    }
    const nodes = tx
      .select()
      .from(kbNodes)
      .where(and(eq(kbNodes.familyId, familyId), gt(kbNodes.change, anchor.change)))
      .orderBy(asc(kbNodes.change))
      .limit(limit + 1)
      .all();
    const gone = tx
      .select({ id: kbNodeTombstones.nodeId, change: kbNodeTombstones.change })
      .from(kbNodeTombstones)
      .where(and(eq(kbNodeTombstones.familyId, familyId), gt(kbNodeTombstones.change, anchor.change)))
      .orderBy(asc(kbNodeTombstones.change))
      .limit(limit + 1)
      .all();
    const all = [...nodes.map((node) => ({ change: node.change, node, id: node.id })), ...gone.map((g) => ({ ...g, node: null }))].sort(
      (a, b) => a.change - b.change,
    );
    const page = all.slice(0, limit);
    const more = all.length > limit;
    const items = itemsOf(tx as unknown as Db, page.flatMap((p) => (p.node ? [p.node] : [])), viewer);
    const hidden = new Set(viewer.canEdit ? [] : items.filter((i) => i.excluded).map((i) => i.id));
    return {
      items: items.filter((i) => !hidden.has(i.id)),
      deleted: page.filter((p) => !p.node || hidden.has(p.id)).map((p) => p.id),
      anchor: encodeAnchor({ epoch: state.epoch, change: more ? page[page.length - 1].change : state.change, canEdit: viewer.canEdit }),
      more,
    };
  });
}

// ---- the status ----

export interface FilesStatus {
  /** Files outside the trash, and their size together. */
  count: number;
  bytes: number;
  /** Files in the trash. */
  trashed: number;
  /** Files no device has read yet. */
  unread: number;
  /** Files the inbox brought that no editor has looked at. */
  new: number;
}

export function filesStatus(db: Db, familyId: string, viewer: Viewer): FilesStatus {
  const own = eq(kbNodes.familyId, familyId);
  const live = and(own, eq(kbNodes.kind, "file"), isNull(kbNodes.trashedWith), visible(db, viewer));
  const files = db
    .select({
      count: count(),
      bytes: sum(kbNodes.size),
      fresh: sql<number>`coalesce(sum(${kbNodes.importedAt} is not null and ${kbNodes.reviewedAt} is null), 0)`,
    })
    .from(kbNodes)
    .where(live)
    .get();
  const trashed = db.select({ n: count() }).from(kbNodes).where(and(own, isNotNull(kbNodes.trashedAt), visible(db, viewer))).get();
  const unread = db
    .select({ n: count() })
    .from(kbDocuments)
    .where(
      and(
        eq(kbDocuments.familyId, familyId),
        isNotNull(kbDocuments.nodeId),
        eq(kbDocuments.trashed, false),
        ne(kbDocuments.status, "excluded"),
        eq(kbDocuments.reader, UNREAD),
      ),
    )
    .get();
  return {
    count: files?.count ?? 0,
    bytes: Number(files?.bytes ?? 0),
    trashed: trashed?.n ?? 0,
    unread: unread?.n ?? 0,
    new: files?.fresh ?? 0,
  };
}

/** Whether the family keeps files on the server (the assistant then works on them there). */
export function hasFiles(db: Pick<Db, "select">, familyId: string): boolean {
  return !!db
    .select({ id: kbNodes.id })
    .from(kbNodes)
    .where(and(eq(kbNodes.familyId, familyId), eq(kbNodes.kind, "file"), isNull(kbNodes.trashedWith)))
    .limit(1)
    .get();
}
