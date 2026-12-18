// Reading the tree of a family's files (`kb_nodes`): nodes, what is below them, their paths.

import { randomUUID } from "node:crypto";
import { and, eq, isNull, sql } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { kbFilesState, kbNodes, kbVersions } from "@/lib/db/schema";
import { HttpError } from "@/lib/api/http";
import { newEpoch } from "./changes";
import { joinPath, nameKey } from "./names";

export type NodeRow = typeof kbNodes.$inferSelect;

/** The id the API takes for the family's root folder. */
export const ROOT = "root";

/** The family's root folder; made, with the family's counter, the first time it is asked for. */
export function rootOf(db: Pick<Db, "select">, familyId: string): NodeRow {
  const find = (tx: Pick<Db, "select">) =>
    tx.select().from(kbNodes).where(and(eq(kbNodes.familyId, familyId), isNull(kbNodes.parentId))).get();
  const found = find(db);
  if (found) return found;
  // Inside a transaction this is a savepoint of it.
  return (db as Db).transaction(
    (tx) => {
      const other = find(tx);
      if (other) return other;
      const now = new Date();
      tx.insert(kbFilesState).values({ familyId, epoch: newEpoch(), change: 1 }).onConflictDoNothing().run();
      return tx
        .insert(kbNodes)
        .values({ id: randomUUID(), familyId, parentId: null, kind: "folder", name: "", nameKey: "", change: 1, createdAt: now, updatedAt: now })
        .returning()
        .get();
    },
    { behavior: "immediate" },
  );
}

/** A node by id (or "root"); null when the family has none. */
export function findNode(tx: Pick<Db, "select">, familyId: string, id: string): NodeRow | null {
  if (id === ROOT) return rootOf(tx, familyId);
  return tx.select().from(kbNodes).where(and(eq(kbNodes.familyId, familyId), eq(kbNodes.id, id))).get() ?? null;
}

export function requireNode(tx: Pick<Db, "select">, familyId: string, id: string): NodeRow {
  const node = findNode(tx, familyId, id);
  if (!node) throw new HttpError(404, "File not found");
  return node;
}

/** A folder to put something in: 404 unknown, 400 a file, 409 in the trash. */
export function requireFolderNode(tx: Pick<Db, "select">, familyId: string, id: string): NodeRow {
  const node = findNode(tx, familyId, id);
  if (!node) throw new HttpError(404, "Folder not found");
  if (node.kind !== "folder") throw new HttpError(400, "The parent isn't a folder");
  if (node.trashedWith) throw new HttpError(409, "The folder is in the trash");
  return node;
}

/** The untrashed child of `parentId` with this name (its key). */
export function childByKey(tx: Pick<Db, "select">, parentId: string, key: string): NodeRow | null {
  return tx.select().from(kbNodes).where(and(eq(kbNodes.parentId, parentId), eq(kbNodes.nameKey, key), isNull(kbNodes.trashedWith))).get() ?? null;
}

/** A file's earlier contents with this hash, or 404. */
export function requireVersion(db: Pick<Db, "select">, nodeId: string, hash: string): typeof kbVersions.$inferSelect {
  const version = db.select().from(kbVersions).where(and(eq(kbVersions.nodeId, nodeId), eq(kbVersions.hash, hash))).get();
  if (!version) throw new HttpError(404, "Version not found");
  return version;
}

/** What is needed of a node below another. */
export interface BelowRow {
  id: string;
  parentId: string | null;
  kind: string;
  name: string;
  hash: string | null;
  trashedWith: string | null;
}

/** A node and everything below it (also what lies in the trash), a folder before its contents. */
export function subtree(tx: Pick<Db, "all">, id: string): BelowRow[] {
  return tx.all<BelowRow>(sql`
    with recursive below(id, depth) as (
      select ${id}, 0
      union all
      select n.id, below.depth + 1 from kb_nodes n join below on n.parent_id = below.id
    )
    select n.id, n.parent_id as parentId, n.kind, n.name, n.hash, n.trashed_with as trashedWith
    from below join kb_nodes n on n.id = below.id
    order by below.depth, n.name_key, n.id`);
}

/** The folders a node is in, the nearest first (the root last). */
export function ancestors(tx: Pick<Db, "all">, node: Pick<NodeRow, "parentId">): BelowRow[] {
  return tx.all<BelowRow>(sql`
    with recursive above(id, depth) as (
      select ${node.parentId}, 0
      union all
      select n.parent_id, above.depth + 1 from kb_nodes n join above on n.id = above.id where n.parent_id is not null
    )
    select n.id, n.parent_id as parentId, n.kind, n.name, n.hash, n.trashed_with as trashedWith
    from above join kb_nodes n on n.id = above.id
    order by above.depth`);
}

/** A node's path from the root ("" for the root itself). */
export function pathOf(tx: Pick<Db, "all">, node: Pick<NodeRow, "parentId" | "name">): string {
  if (node.parentId === null) return "";
  const folders = ancestors(tx, node).map((a) => a.name).reverse().filter(Boolean);
  return [...folders, node.name].join("/");
}

/** The paths of many nodes at once: the family's folders are read when the first is asked for. */
export function pathsOf(db: Pick<Db, "select">, familyId: string): (node: Pick<NodeRow, "parentId" | "name">) => string {
  let folders: Map<string, { parentId: string | null; name: string }> | null = null;
  const known = new Map<string, string>();
  const folderPath = (id: string): string => {
    const cached = known.get(id);
    if (cached !== undefined) return cached;
    const folder = folders!.get(id);
    const path = !folder || folder.parentId === null ? "" : joinPath(folderPath(folder.parentId), folder.name);
    known.set(id, path);
    return path;
  };
  return (node) => {
    if (node.parentId === null) return "";
    folders ??= new Map(
      db
        .select({ id: kbNodes.id, parentId: kbNodes.parentId, name: kbNodes.name })
        .from(kbNodes)
        .where(and(eq(kbNodes.familyId, familyId), eq(kbNodes.kind, "folder")))
        .all()
        .map((f) => [f.id, f]),
    );
    return joinPath(folderPath(node.parentId), node.name);
  };
}

/** The node at a path ("" the root), case ignored, not in the trash. */
export function nodeAtPath(tx: Pick<Db, "select">, familyId: string, path: string): NodeRow | null {
  let node: NodeRow | null = rootOf(tx, familyId);
  for (const part of path.split("/").filter(Boolean)) {
    node = childByKey(tx, node.id, nameKey(part));
    if (!node) return null;
  }
  return node;
}
