// The syncs of linked accounts (fin_bank_syncs): the app starts one (waiting), the worker's
// BankSyncRunner (runner.ts) runs it (running, tan while the bank wants a TAN) until it is done
// or failed; the app polls its row. Finished ones are kept a day.

import { randomUUID } from "node:crypto";
import { and, asc, desc, eq, inArray, lte, sql } from "drizzle-orm";
import { HttpError } from "@/lib/api/http";
import type { Db } from "@/lib/db";
import { finAccounts, finBankLinks, finBankSyncs } from "@/lib/db/schema";
import { getSecretBox } from "@/lib/secrets";
import { BANK_MAX_UNCONFIRMED, LOGIN_REFUSED_MESSAGE, UNCONFIRMED_MESSAGE, getLink } from "./links";
import type { SyncStep, TanChallenge } from "./types";

/** Finished syncs are kept this long. */
export const SYNC_KEEP_MS = 24 * 60 * 60_000;
/** A waiting sync no worker took up within this long is given up when a new one is started. */
const STALE_WAITING_MS = 5 * 60_000;

export const ACTIVE = ["waiting", "running", "tan"] as const;
export type SyncStatus = (typeof ACTIVE)[number] | "done" | "failed";

export type SyncRow = typeof finBankSyncs.$inferSelect;

export interface SyncResult {
  added: number;
  duplicates: number;
  transfers: number;
  splits: number;
  ids: string[];
  /** A full sync's: the account's transactions that now stand for a bank row (same day and
   *  amount; they took the bank's import hash and kept everything else). */
  adopted?: number;
  /** A full sync's: the account's transactions in the fetched days the bank doesn't list (left
   *  as they are; perhaps a CSV file's duplicates). */
  unmatched?: number;
  /** A full sync with the bank's balance: the account's opening balance it set (from the old
   *  value to the new), so the balance is the bank's from its first booking day on. */
  openingCents?: { from: number; to: number };
}

export interface SyncDto {
  id: string;
  accountId: string;
  status: SyncStatus;
  /** Imports the bank's whole history (see SyncResult's adopted / unmatched). */
  full: boolean;
  step: SyncStep | null;
  tan: TanChallenge | null;
  result: SyncResult | null;
  error: string | null;
  createdAt: string;
  updatedAt: string;
}

function parse<T>(text: string | null): T | null {
  if (!text) return null;
  try {
    return JSON.parse(text) as T;
  } catch {
    return null;
  }
}

export function syncDto(r: SyncRow): SyncDto {
  return {
    id: r.id,
    accountId: r.accountId,
    status: r.status as SyncStatus,
    full: r.full,
    step: (r.step as SyncStep | null) ?? null,
    tan: r.status === "tan" ? parse<TanChallenge>(r.tan) : null,
    result: r.status === "done" ? parse<SyncResult>(r.result) : null,
    error: r.error,
    createdAt: r.createdAt.toISOString(),
    updatedAt: r.updatedAt.toISOString(),
  };
}

const ofAccount = (familyId: string, accountId: string) =>
  and(eq(finBankSyncs.familyId, familyId), eq(finBankSyncs.accountId, accountId));

/** The account's latest sync (any status). */
export function latestSync(db: Db, familyId: string, accountId: string): SyncRow | undefined {
  return db
    .select()
    .from(finBankSyncs)
    .where(ofAccount(familyId, accountId))
    .orderBy(desc(finBankSyncs.createdAt), desc(sql`rowid`))
    .get();
}

/** The account's sync that hasn't ended, if any. */
export function activeSync(db: Db, familyId: string, accountId: string): SyncRow | undefined {
  return db
    .select()
    .from(finBankSyncs)
    .where(and(ofAccount(familyId, accountId), inArray(finBankSyncs.status, [...ACTIVE])))
    .orderBy(desc(finBankSyncs.createdAt), desc(sql`rowid`))
    .get();
}

/** What a sync that failed (or was cancelled) is set to. */
export const failedSet = (error: string, now: Date) => ({
  status: "failed",
  step: null,
  tan: null,
  tanInput: null,
  error,
  runToken: null,
  lockedUntil: null,
  updatedAt: now,
});

/**
 * Starts a sync of the linked account (`full`: of the bank's whole history): the one that hasn't
 * ended yet if there is one (created: false; it stays what it is), else a new waiting one. 409 without a link, and while a lockout guard holds (the
 * bank refused the login last time; too many TAN challenges without a confirmed TAN).
 */
export function startSync(
  db: Db,
  familyId: string,
  accountId: string,
  userId: string | null,
  now: Date,
  full = false,
): { sync: SyncRow; created: boolean } {
  // Synchronous (better-sqlite3), so no other request comes in between.
  const link = getLink(db, familyId, accountId);
  if (!link) throw new HttpError(409, "This account isn't linked to a bank");
  const active = activeSync(db, familyId, accountId);
  if (active) {
    if (!(active.status === "waiting" && now.getTime() - active.createdAt.getTime() > STALE_WAITING_MS)) {
      return { sync: active, created: false };
    }
    // Nobody took it up (no worker running?): it gives way to the new one.
    db.update(finBankSyncs)
      .set(failedSet("The sync didn't start", now))
      .where(and(eq(finBankSyncs.id, active.id), eq(finBankSyncs.status, "waiting")))
      .run();
  }
  if (link.loginRefused) throw new HttpError(409, LOGIN_REFUSED_MESSAGE);
  if (link.unconfirmedTans >= BANK_MAX_UNCONFIRMED) throw new HttpError(409, UNCONFIRMED_MESSAGE);
  const row: SyncRow = {
    id: randomUUID(),
    familyId,
    accountId,
    userId,
    status: "waiting",
    full,
    step: null,
    tan: null,
    tanInput: null,
    result: null,
    error: null,
    runToken: null,
    lockedUntil: null,
    createdAt: now,
    updatedAt: now,
  };
  db.insert(finBankSyncs).values(row).run();
  return { sync: row, created: true };
}

/** The family's linked accounts, in the accounts' order. */
function linkedAccounts(db: Db, familyId: string): string[] {
  return db
    .select({ id: finBankLinks.accountId })
    .from(finBankLinks)
    .innerJoin(finAccounts, and(eq(finAccounts.familyId, finBankLinks.familyId), eq(finAccounts.id, finBankLinks.accountId)))
    .where(eq(finBankLinks.familyId, familyId))
    .orderBy(asc(finAccounts.position), asc(finAccounts.name), asc(finAccounts.id))
    .all()
    .map((r) => r.id);
}

/**
 * Starts a sync of every linked account of the family ("Sync All"), in the accounts' order: the
 * worker runs those with the same bank login one after the other on one session, so one TAN does
 * for them all. An account whose sync hasn't ended keeps it; one a lockout guard holds gets a
 * failed sync with the guard's message (so every account has its answer). Returns the syncs.
 */
export function startAllSyncs(db: Db, familyId: string, userId: string | null, now: Date): SyncRow[] {
  return linkedAccounts(db, familyId).map((accountId) => {
    try {
      return startSync(db, familyId, accountId, userId, now).sync;
    } catch (err) {
      if (!(err instanceof HttpError) || err.status !== 409) throw err;
      const row: SyncRow = {
        id: randomUUID(),
        familyId,
        accountId,
        userId,
        full: false,
        result: null,
        createdAt: now,
        ...failedSet(err.message, now),
      };
      db.insert(finBankSyncs).values(row).run();
      return row;
    }
  });
}

/** The latest sync of each of the family's linked accounts (those that have one), in the
 *  accounts' order. */
export function latestSyncs(db: Db, familyId: string): SyncRow[] {
  return linkedAccounts(db, familyId).flatMap((accountId) => {
    const sync = latestSync(db, familyId, accountId);
    return sync ? [sync] : [];
  });
}

/** Cancels every sync of the family's accounts that hasn't ended. */
export function cancelAllSyncs(db: Db, familyId: string, now: Date): void {
  db.update(finBankSyncs)
    .set(failedSet("Cancelled", now))
    .where(and(eq(finBankSyncs.familyId, familyId), inArray(finBankSyncs.status, [...ACTIVE])))
    .run();
}

/** Cancels the account's sync that hasn't ended (the worker notices at its next tick); returns
 *  it, or the latest one when none runs. */
export function cancelSync(db: Db, familyId: string, accountId: string, now: Date): SyncRow | undefined {
  cancelActive(db, familyId, accountId, now);
  return latestSync(db, familyId, accountId);
}

/** Marks the account's syncs that haven't ended failed ("Cancelled"). */
export function cancelActive(db: Db, familyId: string, accountId: string, now: Date): void {
  db.update(finBankSyncs)
    .set(failedSet("Cancelled", now))
    .where(and(ofAccount(familyId, accountId), inArray(finBankSyncs.status, [...ACTIVE])))
    .run();
}

/** The TAN the user typed, for the worker; 409 unless the sync waits for a typed one. */
export function submitTan(db: Db, familyId: string, accountId: string, rawTan: unknown, now: Date): SyncRow {
  if (typeof rawTan !== "string") throw new HttpError(400, "tan is required");
  const tan = rawTan.replace(/\s+/g, "");
  if (!/^[0-9A-Za-z]{1,32}$/.test(tan)) throw new HttpError(400, "tan doesn't look like a TAN");
  const sync = activeSync(db, familyId, accountId);
  const challenge = sync?.status === "tan" ? parse<TanChallenge>(sync.tan) : null;
  if (!sync || !challenge || challenge.type === "push") throw new HttpError(409, "No TAN is asked for");
  if (sync.tanInput) throw new HttpError(409, "The TAN was sent already");
  const set = { tanInput: getSecretBox().seal(tan), updatedAt: now };
  const changed = db
    .update(finBankSyncs)
    .set(set)
    .where(and(eq(finBankSyncs.id, sync.id), eq(finBankSyncs.status, "tan"), sql`${finBankSyncs.tanInput} is null`))
    .run().changes;
  if (!changed) throw new HttpError(409, "No TAN is asked for");
  return { ...sync, ...set };
}

/** Removes finished syncs older than SYNC_KEEP_MS (cleanup). */
export function pruneSyncs(db: Db, now: Date): number {
  return db
    .delete(finBankSyncs)
    .where(
      and(
        inArray(finBankSyncs.status, ["done", "failed"]),
        lte(finBankSyncs.updatedAt, new Date(now.getTime() - SYNC_KEEP_MS)),
      ),
    )
    .run().changes;
}
