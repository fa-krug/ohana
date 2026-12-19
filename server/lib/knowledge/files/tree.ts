// Reading a family's files (`kb_nodes`): the root node, and the files, every one of them directly in
// it. Folders aren't used any more (flatten.ts made tags of those there were).

import { randomUUID } from "node:crypto";
import { and, eq, isNull } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { kbFilesState, kbNodes, kbVersions } from "@/lib/db/schema";
import { HttpError } from "@/lib/api/http";
import { newEpoch } from "./changes";
import { nameKey } from "./names";

export type NodeRow = typeof kbNodes.$inferSelect;

/** The id the API takes for the family's root node (the parent of every file). */
export const ROOT = "root";

/** The family's root node; made, with the family's counter, the first time it is asked for. */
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

/** Whether `id` names the family's root ("root" or its id): the only place a file can be. */
export function isRootId(tx: Pick<Db, "select">, familyId: string, id: string): boolean {
  return id === ROOT || id === rootOf(tx, familyId).id;
}

/** 400 unless `id` is the root's: files aren't in folders (any more). */
export function requireRootId(tx: Pick<Db, "select">, familyId: string, id: string, field = "parentId"): void {
  if (!isRootId(tx, familyId, id)) throw new HttpError(400, `${field} can only be the top (${ROOT}): files aren't in folders, tags sort them`);
}

export function requireNode(tx: Pick<Db, "select">, familyId: string, id: string): NodeRow {
  const node = findNode(tx, familyId, id);
  if (!node) throw new HttpError(404, "File not found");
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

/** A node's path: its name, as every file is at the top ("" for the root itself). */
export function pathOf(node: Pick<NodeRow, "parentId" | "name">): string {
  return node.parentId === null ? "" : node.name;
}

/** The untrashed file with this name ("" the root), case ignored. */
export function nodeAtPath(tx: Pick<Db, "select">, familyId: string, path: string): NodeRow | null {
  const root = rootOf(tx, familyId);
  return path ? childByKey(tx, root.id, nameKey(path)) : root;
}
