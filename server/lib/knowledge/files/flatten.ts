// Folders aren't used any more: every file is directly in its family's root node, and what the
// folders said are tags. A database from before (or a backup of one put back) still has folders:
// at the server's start (http/index.ts) each family's files are flattened once, in one immediate
// transaction per family. Nothing to do once a family has no folder but its root.
//
// A file below Archiv/Comdirect/2024 gets the tags Archiv, Comdirect, 2024 after its own (one it
// has already, case ignored, isn't added twice). Files at the top keep their names; the others,
// in the order of their paths, take theirs or, when it is taken by then, one with a number. In the
// trash names may be taken twice: a trashed file keeps its own. One a folder took to the trash
// with it lies there on its own now, since the folder's trashing. Then the folders go, and the
// family's epoch is new: every device reads its files anew (their anchors answer 410), so the
// Finder and Files extension drops the folders.

import { and, eq, isNotNull } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { kbNodes } from "@/lib/db/schema";
import { parseJsonArray } from "../documents";
import { bumpNodes, renewFilesEpoch } from "./changes";
import { updateEntry } from "./entries";
import { nameKey, withFolderTags } from "./names";
import { nameIn } from "./store";
import { type NodeRow, rootOf } from "./tree";

export interface Flattened {
  familyId: string;
  /** Files that were in a folder, now at the top. */
  files: number;
  /** Folders that are gone. */
  folders: number;
}

const FOLDER = and(eq(kbNodes.kind, "folder"), isNotNull(kbNodes.parentId));

/** Flattens the files of every family that has folders; what happened, per family. A family that
 *  fails (logged) keeps its folders until the next start; the others go on. */
export function flattenFolders(db: Db, now: Date): Flattened[] {
  const due = db.selectDistinct({ familyId: kbNodes.familyId }).from(kbNodes).where(FOLDER).all();
  return due.flatMap(({ familyId }) => {
    try {
      const done = flattenFamily(db, familyId, now);
      return done.folders > 0 ? [done] : [];
    } catch (err) {
      console.error(`[files] family ${familyId}: the folders can't be made tags (tried again at the next start):`, err);
      return [];
    }
  });
}

/** The folders a node is in, the top first (the root not among them). */
function foldersOf(node: NodeRow, byId: Map<string, NodeRow>): NodeRow[] {
  const out: NodeRow[] = [];
  let at = node.parentId ? byId.get(node.parentId) : undefined;
  while (at?.parentId && out.length < byId.size) {
    out.unshift(at);
    at = byId.get(at.parentId);
  }
  return out;
}

export function flattenFamily(db: Db, familyId: string, now: Date): Flattened {
  return db.transaction(
    (tx) => {
      const nodes = tx.select().from(kbNodes).where(eq(kbNodes.familyId, familyId)).all();
      const folders = nodes.filter((n) => n.kind === "folder" && n.parentId !== null);
      if (!folders.length) return { familyId, files: 0, folders: 0 };
      const root = rootOf(tx, familyId);
      const byId = new Map(nodes.map((n) => [n.id, n]));
      const moving = nodes
        .filter((n) => n.kind === "file" && n.parentId !== root.id)
        .map((node) => {
          const above = foldersOf(node, byId);
          return { node, above, key: [...above.map((f) => f.nameKey), node.nameKey].join("\0") };
        })
        .sort((a, b) => (a.key < b.key ? -1 : a.key > b.key ? 1 : a.node.id < b.node.id ? -1 : 1));

      for (const { node, above } of moving) {
        const tags = withFolderTags(parseJsonArray<string>(node.tags) ?? [], above.map((f) => f.name));
        // Taken to the trash by a folder: there on its own now, since then.
        const alone =
          node.trashedWith && node.trashedWith !== node.id
            ? { trashedWith: node.id, trashedAt: byId.get(node.trashedWith)?.trashedAt ?? now }
            : {};
        const name = node.trashedWith ? node.name : nameIn(tx, root.id, node.name, { rename: true });
        tx.update(kbNodes)
          .set({ parentId: root.id, name, nameKey: nameKey(name), tags: JSON.stringify(tags), ...alone })
          .where(eq(kbNodes.id, node.id))
          .run();
        updateEntry(tx, node.id, { path: name, tags }, now);
      }
      bumpNodes(tx, familyId, moving.map((m) => m.node.id), now);
      // Nothing is in them any more (subfolders go with their folder anyway).
      tx.delete(kbNodes).where(and(eq(kbNodes.familyId, familyId), FOLDER)).run();
      renewFilesEpoch(tx, familyId);
      return { familyId, files: moving.length, folders: folders.length };
    },
    { behavior: "immediate" },
  );
}
