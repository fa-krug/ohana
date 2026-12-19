// The counter behind `GET /knowledge/files/changes`: every write to a family's files gives each
// node it changed the next number, in the same immediate transaction as the write. So the nodes
// with a number above an anchor's are exactly what changed since, however the writes interleave.
//
// Only the schema is imported here: lib/knowledge/documents.ts uses it too (leaving a document
// out or letting it back in changes what viewers see of its file).

import { randomBytes } from "node:crypto";
import { eq, sql } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { kbFilesState, kbNodes } from "@/lib/db/schema";

/** Db or a transaction of it. */
export type FilesTx = Pick<Db, "select" | "insert" | "update" | "delete" | "all" | "run">;

export const newEpoch = () => randomBytes(8).toString("hex");

/** Takes the next `count` numbers of the family's counter; the first of them. */
export function takeChanges(tx: FilesTx, familyId: string, count = 1): number {
  const row = tx
    .update(kbFilesState)
    .set({ change: sql`${kbFilesState.change} + ${count}` })
    .where(eq(kbFilesState.familyId, familyId))
    .returning({ change: kbFilesState.change })
    .get();
  if (!row) throw new Error(`No file state for family ${familyId}`);
  return row.change - count + 1;
}

/** Marks nodes as changed, in this order. */
export function bumpNodes(tx: FilesTx, familyId: string, ids: readonly string[], now: Date): void {
  if (!ids.length) return;
  let change = takeChanges(tx, familyId, ids.length);
  for (const id of ids) tx.update(kbNodes).set({ change: change++, updatedAt: now }).where(eq(kbNodes.id, id)).run();
}

/** Makes every device read its files anew: their anchors answer 410 from now on. For a database
 *  brought back from a backup, whose counter is behind what the devices have seen. */
export function renewFilesEpochs(db: Pick<Db, "select" | "update">): void {
  for (const { familyId } of db.select({ familyId: kbFilesState.familyId }).from(kbFilesState).all()) renewFilesEpoch(db, familyId);
}

/** The same for one family (its files were rearranged as a whole: flatten.ts). */
export function renewFilesEpoch(db: Pick<Db, "update">, familyId: string): void {
  db.update(kbFilesState).set({ epoch: newEpoch() }).where(eq(kbFilesState.familyId, familyId)).run();
}
