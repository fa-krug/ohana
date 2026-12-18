// How the backup to S3-compatible storage is doing, as members (GET /knowledge/status `backup`) and
// administrators (GET /api/v1/admin/backup) read it: whether it is set up, when one last went
// through, when the newest database copy went up, how many files wait for it and the last problem
// (null once one goes through), without a path or an address: a code with its numbers, and as an
// English sentence (problem.ts).

import { eq } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { backupState } from "@/lib/db/schema";
import { backupConfigured } from "./config";
import type { Problem } from "./problem";

export interface BackupStatus {
  configured: boolean;
  lastAt: string | null;
  databaseAt: string | null;
  pending: number;
  error: string | null;
  problem: Problem | null;
}

export function backupStatus(db: Db): BackupStatus {
  const row = db.select().from(backupState).where(eq(backupState.id, 1)).get();
  return {
    configured: backupConfigured(),
    lastAt: row?.lastAt?.toISOString() ?? null,
    databaseAt: row?.databaseAt?.toISOString() ?? null,
    pending: row?.pending ?? 0,
    error: row?.error ?? null,
    problem: row?.problem ? (JSON.parse(row.problem) as Problem) : null,
  };
}
