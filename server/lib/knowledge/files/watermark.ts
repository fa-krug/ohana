// Notices that an older copy of the database was put in place (docs/self-hosting.md, going back to a
// night's copy): its counter of changes (`kb_files_state`) is behind what the devices have seen, and
// what they'd hear from then on would be wrong. The server notes the newest state in a small file
// beside the database, every few seconds and as it stops, and compares at its start. Behind (or from
// another epoch): every device reads its files anew (their anchors answer 410), and files added since
// the copy, known by their contents only, go into the folder "Recovered" (recover.ts).
//
// No file yet (a first start, a database moved to another place) says nothing. After `restore-s3` on
// the same machine it fires once more than needed, which does no harm.

import { readFileSync, renameSync, writeFileSync } from "node:fs";
import type { Db } from "@/lib/db";
import { families, kbFilesState } from "@/lib/db/schema";
import { mediaRoot } from "@/lib/meals/images/config";
import { renewFilesEpochs } from "./changes";
import { recoverContents } from "./recover";

/** Beside the database. */
export const FILES_STATE_FILE = "files-state.json";

type States = Record<string, { epoch: string; change: number }>;

const current = (db: Db): States =>
  Object.fromEntries(
    db
      .select({ familyId: kbFilesState.familyId, epoch: kbFilesState.epoch, change: kbFilesState.change })
      .from(kbFilesState)
      .orderBy(kbFilesState.familyId)
      .all()
      .map(({ familyId, epoch, change }) => [familyId, { epoch, change }]),
  );

function noted(file: string): string | null {
  try {
    return readFileSync(file, "utf8");
  } catch {
    return null;
  }
}

function statesOf(text: string | null): States {
  try {
    const { families } = JSON.parse(text ?? "{}");
    return families && typeof families === "object" ? families : {};
  } catch {
    return {};
  }
}

/** Notes how far the families' files have changed, when that isn't what the file says. */
export function rememberFilesState(db: Db, file: string): void {
  const text = JSON.stringify({ families: current(db) });
  if (text === noted(file)) return;
  writeFileSync(`${file}.tmp`, text);
  renameSync(`${file}.tmp`, file);
}

/** At the server's start: whether the database is an older one than the last time, dealt with. */
export function checkFilesState(db: Db, file: string, now = new Date()): boolean {
  const before = statesOf(noted(file));
  const state = current(db);
  const known = new Set(db.select({ id: families.id }).from(families).all().map((f) => f.id));
  const behind = Object.entries(before).some(([familyId, was]) => {
    if (!known.has(familyId)) return false; // deleted, or not there yet: nothing a device could go on from
    const is = state[familyId];
    return !is || is.epoch !== was?.epoch || is.change < was.change;
  });
  if (behind) {
    renewFilesEpochs(db);
    const { recovered } = recoverContents(db, mediaRoot(), now);
    console.warn(
      `[files] this is an older database than the last one: the apps read the family's files anew${
        recovered ? `, and ${recovered} added since are in the folder "Recovered"` : ""
      }`,
    );
  }
  rememberFilesState(db, file);
  return behind;
}
