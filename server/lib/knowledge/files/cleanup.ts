// Maintenance of the family's files (the worker's cleanup): the trash and earlier versions after
// 30 days, tombstones after 90, and about once an hour the folder of blobs itself (temporary files
// left behind, contents nothing needs).

import type { Db } from "@/lib/db";
import { moduleEnabled } from "@/lib/server-info";
import { sweepFiles } from "./blobs";
import { pruneTombstones, pruneVersions, purgeTrash } from "./store";

const SWEEP_EVERY_MS = 60 * 60 * 1000;
const swept = new WeakMap<Db, number>();

/** How much went. With the module off the files stay as they are; only leftovers go. */
export function cleanupFiles(db: Db, now: Date): number {
  let gone = moduleEnabled("knowledge") ? purgeTrash(db, now) + pruneVersions(db, now) + pruneTombstones(db, now) : 0;
  const last = swept.get(db);
  if (last === undefined || Math.abs(now.getTime() - last) >= SWEEP_EVERY_MS) {
    swept.set(db, now.getTime());
    const { temps, blobs } = sweepFiles(db, now);
    gone += temps + blobs;
  }
  return gone;
}
