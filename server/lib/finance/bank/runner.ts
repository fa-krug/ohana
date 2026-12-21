// The worker's bank sync loop (like the recipe imports' ImportRunner): every tick renews the
// leases of the syncs it runs (aborting those whose row was cancelled or deleted), fails the
// syncs another worker lost and claims the waiting ones with a compare-and-swap UPDATE (status,
// run token, lease), running each WITHOUT awaiting.
//
// A sync is never run twice: the bank counts TAN challenges, and a few without a confirmed TAN
// lock the online banking. So a lost one (its worker died, or this one stops) is marked failed
// ("Interrupted"), and nothing the bank is asked for that could raise a challenge is retried.
//
// Accounts with the same bank login (links.ts `loginKey`) are one login at the bank: their syncs
// run one after the other, never side by side, and share the session (comdirect's refresh token
// changes with every use), so syncing them all ("Sync All") asks for one TAN. They share the
// lockout guards too, and when one's login fails at the TAN (or is refused) the others waiting
// fail with it instead of asking the bank again.

import { randomUUID } from "node:crypto";
import { setTimeout as sleep } from "node:timers/promises";
import { and, asc, eq, gte, inArray, lte, sql } from "drizzle-orm";
import { randomToken } from "@/lib/api/http";
import { addDays } from "@/lib/calendar/dates";
import type { Db } from "@/lib/db";
import { finAccounts, finBankLinks, finBankSyncs, finTransactions } from "@/lib/db/schema";
import { importHashes, importHashOf, importTransactions } from "@/lib/finance/finance";
import { DrizzleFinanceStore, type TransactionRow } from "@/lib/finance/store";
import { getSecretBox } from "@/lib/secrets";
import { moduleEnabled } from "@/lib/server-info";
import {
  BANK_MAX_UNCONFIRMED,
  LOGIN_REFUSED_MESSAGE,
  UNCONFIRMED_MESSAGE,
  type LinkRow,
  getLink,
  linksOfLogin,
  loginKey,
  openCredentials,
  openSession,
  sealSession,
} from "./links";
import { PROVIDERS } from "./providers";
import { type SyncResult, type SyncRow, failedSet } from "./queue";
import { BankError, type BankProvider, type BankStatement, type SyncHooks, type SyncTiming } from "./types";
import { JobRunner } from "@/lib/settle";
import { serverSettings } from "@/lib/settings/current";

/** The lease a running sync holds; renewed every tick. */
export const SYNC_LEASE_MS = 60_000;
/** How long one sync may take (a TAN may take 5 minutes). */
export const SYNC_TIMEOUT_MS = 12 * 60_000;
/** Later syncs start this many days before the last booking day imported (late bookings). */
export const RESYNC_DAYS = 14;
/** The first sync of an empty account goes this far back. */
export const FIRST_SYNC_DAYS = 730;
/** A full sync (the bank's whole history) asks for this many days back; the bank gives what it
 *  has (comdirect pages through up to 100 × 500 rows, a card's newest 500). */
export const FULL_SYNC_DAYS = 3653;

/** What the waiting syncs of a login are failed with when a sync of the same login raised a TAN
 *  challenge that wasn't confirmed, or the bank refused the login: each would ask the bank again. */
export const LOGIN_FAILED_MESSAGE =
  "Not synced: the bank login for another account with the same login didn't succeed. Sync again.";

/** The largest opening balance (cents) the account's checks allow (fin_transactions' bound). */
const MAX_OPENING_CENTS = 100_000_000_000_000;

const DEFAULT_TIMING: SyncTiming = {
  requestTimeoutMs: 30_000,
  tanTimeoutMs: 5 * 60_000,
  pushPollMs: 2000,
};

export interface BankSyncRunnerOptions {
  /** The network (tests: the fake comdirect). */
  fetch?: typeof fetch;
  providers?: Record<string, BankProvider>;
  now?: () => Date;
  leaseMs?: number;
  timeoutMs?: number;
  timing?: Partial<SyncTiming>;
  /** How often the row is looked at for a typed TAN. */
  tanPollMs?: number;
  maxConcurrent?: number;
  log?: (msg: string) => void;
}

interface Running {
  abort: AbortController;
  token: string;
}

/** The server's local day of `d`. */
function localDay(d: Date): string {
  const pad = (n: number) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
}

export class BankSyncRunner extends JobRunner<Running> {
  private readonly fetch: typeof fetch;
  private readonly providers: Record<string, BankProvider>;
  private readonly now: () => Date;
  private readonly leaseMs: number;
  private readonly timeoutMs: number;
  private readonly timing: SyncTiming;
  private readonly tanPollMs: number;
  private readonly concurrency: number | null;
  /** The settings' `advanced.bankSyncMaxConcurrent` unless given: read at every tick. */
  private get maxConcurrent(): number {
    return this.concurrency ?? serverSettings().advanced.bankSyncMaxConcurrent;
  }
  private readonly log: (msg: string) => void;

  constructor(
    private readonly db: Db,
    opts: BankSyncRunnerOptions = {},
  ) {
    super();
    this.fetch = opts.fetch ?? fetch;
    this.providers = opts.providers ?? PROVIDERS;
    this.now = opts.now ?? (() => new Date());
    this.leaseMs = opts.leaseMs ?? SYNC_LEASE_MS;
    this.timeoutMs = opts.timeoutMs ?? SYNC_TIMEOUT_MS;
    this.timing = { ...DEFAULT_TIMING, ...opts.timing };
    this.tanPollMs = opts.tanPollMs ?? 250;
    this.concurrency = opts.maxConcurrent ?? null;
    this.log = opts.log ?? ((m) => console.log(`[bank] ${m}`));
  }

  get active(): number {
    return this.running.size;
  }

  /** Renews the leases of its own syncs, fails lost ones, then claims and starts waiting ones;
   *  returns how many were started. Never throws. */
  tick(now = this.now()): number {
    if (this.stopped || !moduleEnabled("finance")) return 0;
    let started = 0;
    try {
      for (const [id, run] of this.running) {
        const held = this.db
          .update(finBankSyncs)
          .set({ lockedUntil: new Date(now.getTime() + this.leaseMs) })
          .where(and(eq(finBankSyncs.id, id), eq(finBankSyncs.runToken, run.token)))
          .run().changes === 1;
        if (!held) run.abort.abort("lost");
      }
      const lost = this.db
        .select()
        .from(finBankSyncs)
        .where(and(inArray(finBankSyncs.status, ["running", "tan"]), lte(finBankSyncs.lockedUntil, now)))
        .all();
      for (const row of lost) {
        if (this.running.has(row.id)) continue;
        const failed = this.db
          .update(finBankSyncs)
          .set(failedSet("Interrupted", now))
          .where(and(eq(finBankSyncs.id, row.id), eq(finBankSyncs.status, row.status), heldBy(row.runToken)))
          .run().changes === 1;
        if (failed) this.log(`sync ${row.id} was interrupted (its worker went away)`);
      }
      const waiting = this.db
        .select()
        .from(finBankSyncs)
        .where(eq(finBankSyncs.status, "waiting"))
        .orderBy(asc(finBankSyncs.createdAt), asc(sql`rowid`))
        .all();
      if (waiting.length) {
        // One sync per bank login at a time (by any worker): the next one takes over its session.
        const busy = new Set(
          this.db
            .select()
            .from(finBankSyncs)
            .where(inArray(finBankSyncs.status, ["running", "tan"]))
            .all()
            .map((r) => this.loginOf(r)),
        );
        for (const row of waiting) {
          if (this.running.size >= this.maxConcurrent) break;
          const login = this.loginOf(row);
          if (login !== null && busy.has(login)) continue;
          if (this.start(row, now)) {
            started += 1;
            busy.add(login);
          }
        }
      }
    } catch (err) {
      console.error("[bank] tick failed:", err);
    }
    return started;
  }

  /** The bank login a sync's account uses (with its family); null without a readable link. */
  private loginOf(row: SyncRow): string | null {
    const link = getLink(this.db, row.familyId, row.accountId);
    const key = link ? loginKey(link) : null;
    return key === null ? null : `${row.familyId}|${key}`;
  }

  private start(row: SyncRow, now: Date): boolean {
    const token = randomToken(32);
    const claimed = this.db
      .update(finBankSyncs)
      .set({ status: "running", step: "login", runToken: token, lockedUntil: new Date(now.getTime() + this.leaseMs), updatedAt: now })
      .where(and(eq(finBankSyncs.id, row.id), eq(finBankSyncs.status, "waiting"), heldBy(row.runToken)))
      .run().changes === 1;
    if (!claimed) return false;
    const run: Running = { abort: new AbortController(), token };
    this.running.set(row.id, run);
    const p = this.run(row, run)
      .catch((err) => console.error(`[bank] sync ${row.id} failed:`, err))
      .finally(() => {
        this.running.delete(row.id);
        this.done.delete(row.id);
      });
    this.done.set(row.id, p);
    return true;
  }

  private async run(row: SyncRow, run: Running): Promise<void> {
    const timeout = AbortSignal.timeout(this.timeoutMs);
    const signal = AbortSignal.any([run.abort.signal, timeout]);
    const mine = and(eq(finBankSyncs.id, row.id), eq(finBankSyncs.runToken, run.token));
    /** Changes the row while this run still holds it; else stops the run. */
    const update = (set: Partial<SyncRow>) => {
      const held = this.db.update(finBankSyncs).set({ ...set, updatedAt: this.now() }).where(mine).run().changes === 1;
      if (!held) {
        run.abort.abort("lost");
        throw new Error("The sync was cancelled");
      }
    };
    /** Whether this run left the login in a state another try would make worse. */
    const login = { challenged: false, refused: false };
    let others: string[] = [];
    try {
      const link = getLink(this.db, row.familyId, row.accountId);
      if (!link) throw new BankError("This account isn't linked to a bank anymore");
      const provider = Object.hasOwn(this.providers, link.provider) ? this.providers[link.provider] : undefined;
      if (!provider) throw new BankError(`Ohana doesn't know the bank "${link.provider}"`);
      if (link.loginRefused) throw new BankError(LOGIN_REFUSED_MESSAGE);
      if (link.unconfirmedTans >= BANK_MAX_UNCONFIRMED) throw new BankError(UNCONFIRMED_MESSAGE);
      const credentials = openCredentials(link);
      if (!credentials) throw new BankError("The bank connection can't be read any more: save it again");
      const from = row.full ? addDays(localDay(this.now()), -FULL_SYNC_DAYS) : this.firstDay(link);
      const sameLogin = linksOfLogin(this.db, link);
      others = sameLogin.filter((l) => l.accountId !== link.accountId).map((l) => l.accountId);
      // Its own session, else one another account of the login keeps (e.g. linked later).
      const session = [link, ...sameLogin].map(openSession).find((s) => s !== null) ?? null;
      const statement = await provider.fetchStatement({
        credentials,
        iban: link.iban,
        card: link.card,
        session,
        from,
        signal,
        fetch: this.fetch,
        now: this.now,
        timing: this.timing,
        hooks: this.hooks(link, [link.accountId, ...others], login, row.id, run, signal, update),
      });
      update({ status: "running", step: "import", tan: null });
      const result = await this.import(link, statement, from, row.full);
      update({ status: "done", step: null, tanInput: null, result: JSON.stringify(result), runToken: null, lockedUntil: null });
    } catch (err) {
      if (run.abort.signal.aborted) {
        // Cancelled or deleted: nothing to tell. The worker stops: interrupted, never run again.
        if (run.abort.signal.reason === "stop") {
          this.db.update(finBankSyncs).set(failedSet("Interrupted", this.now())).where(mine).run();
        }
        return;
      }
      const message = timeout.aborted
        ? "The sync took too long"
        : err instanceof BankError
          ? err.message
          : "The sync failed";
      if (!(err instanceof BankError) && !timeout.aborted) console.error(`[bank] sync ${row.id} failed:`, err);
      this.db.update(finBankSyncs).set(failedSet(message, this.now())).where(mine).run();
      if ((login.challenged || login.refused) && others.length) {
        this.db
          .update(finBankSyncs)
          .set(failedSet(LOGIN_FAILED_MESSAGE, this.now()))
          .where(
            and(
              eq(finBankSyncs.familyId, row.familyId),
              inArray(finBankSyncs.accountId, others),
              eq(finBankSyncs.status, "waiting"),
            ),
          )
          .run();
      }
    }
  }

  /** The provider's hooks for the sync `id` of `link`; what is the login's (the guards, the
   *  session) goes to every link of `accounts` (those with the same login). */
  private hooks(
    link: LinkRow,
    accounts: string[],
    login: { challenged: boolean; refused: boolean },
    id: string,
    run: Running,
    signal: AbortSignal,
    update: (set: Partial<SyncRow>) => void,
  ): SyncHooks {
    const linkKey = and(eq(finBankLinks.familyId, link.familyId), inArray(finBankLinks.accountId, accounts));
    const current = () =>
      this.db
        .select({ runToken: finBankSyncs.runToken, tanInput: finBankSyncs.tanInput })
        .from(finBankSyncs)
        .where(eq(finBankSyncs.id, id))
        .get();
    const assertHeld = () => {
      if (current()?.runToken !== run.token) {
        run.abort.abort("lost");
        throw new Error("The sync was cancelled");
      }
    };
    return {
      step: (step) => update({ step }),
      loginRefused: () => {
        login.refused = true;
        this.db.update(finBankLinks).set({ loginRefused: true }).where(linkKey).run();
      },
      challenging: () => {
        // Not when it was cancelled meanwhile: a challenge nobody answers counts.
        assertHeld();
        login.challenged = true;
        this.db
          .update(finBankLinks)
          .set({ unconfirmedTans: sql`${finBankLinks.unconfirmedTans} + 1` })
          .where(linkKey)
          .run();
      },
      challenge: (tan) => update({ status: "tan", step: "tan", tan: JSON.stringify(tan) }),
      waitForTan: async (ms) => {
        const until = Date.now() + ms;
        for (;;) {
          const row = current();
          if (row?.runToken !== run.token) {
            run.abort.abort("lost");
            throw new Error("The sync was cancelled");
          }
          if (row.tanInput) {
            update({ tanInput: null });
            return getSecretBox().open(row.tanInput);
          }
          if (Date.now() >= until) throw new BankError("The TAN wasn't entered in time");
          await sleep(this.tanPollMs, undefined, { signal });
        }
      },
      confirming: () => update({ status: "running", step: "tan", tan: null, tanInput: null }),
      confirmed: () => {
        login.challenged = false;
        this.db.update(finBankLinks).set({ unconfirmedTans: 0 }).where(linkKey).run();
      },
      saveSession: (session) => {
        this.db.update(finBankLinks).set({ session: sealSession(session) }).where(linkKey).run();
      },
    };
  }

  /** The first booking day to fetch: a while before the last one imported, but never before the
   *  day the first sync started at (`syncedFrom`: the days before it came from elsewhere, e.g.
   *  CSV files, whose texts differ); on the first sync of an account with transactions its
   *  latest day (bookings later that day; see `import`); of an empty account, two years back. */
  private firstDay(link: LinkRow): string {
    if (link.syncedThrough) {
      const day = addDays(link.syncedThrough, -RESYNC_DAYS);
      return link.syncedFrom && link.syncedFrom > day ? link.syncedFrom : day;
    }
    const latest = this.db
      .select({ day: sql<string | null>`max(${finTransactions.day})` })
      .from(finTransactions)
      .where(and(eq(finTransactions.familyId, link.familyId), eq(finTransactions.accountId, link.accountId)))
      .get()?.day;
    if (latest) return latest;
    return addDays(localDay(this.now()), -FIRST_SYNC_DAYS);
  }

  /** Adds the bank's rows that aren't there yet to the account. On the floor's day (the first
   *  sync's first day: the account's latest day then) the account may hold the same bookings
   *  from elsewhere: a bank row with the amount of one of that day's other transactions counts
   *  as that one (one to one; see `matchExisting`). A full sync does that on every day fetched
   *  and the transaction takes the bank row's import hash and source (adopted: its category,
   *  note, links and text stay), so later syncs know it; the account's transactions from the bank's first
   *  row on that the bank doesn't list are counted (unmatched) and left alone. A full sync with
   *  the bank's balance also sets the account's opening balance (see `setOpening`); every sync
   *  with one keeps it on the link (bank_balance_cents / _at). */
  private async import(link: LinkRow, statement: BankStatement, requested: string, full: boolean): Promise<SyncResult> {
    const store = new DrizzleFinanceStore(this.db);
    const now = this.now();
    const createdAt = now.toISOString();
    // The bank may have given fewer rows than asked for (a card's newest 500).
    const from = statement.from && statement.from > requested ? statement.from : requested;
    const rows: TransactionRow[] = statement.rows.map((r) => ({
      family_id: link.familyId,
      id: randomUUID(),
      day: r.day,
      amount_cents: r.amountCents,
      payee: r.payee,
      description: r.description,
      category_id: null,
      note: "",
      import_hash: null,
      source: "bank",
      account_id: link.accountId,
      transfer_id: null,
      split_of: null,
      created_at: createdAt,
    }));
    // A booking's own reference names it; rows without one count by their content, like a CSV row.
    const hashes: string[] = [];
    const unnamed = statement.rows.flatMap((r, i) => (r.reference ? [] : [i]));
    const byContent = await importHashes(unnamed.map((i) => rows[i]), link.accountId);
    let k = 0;
    for (const r of statement.rows) {
      hashes.push(
        r.reference ? await importHashOf(`bank|${link.provider}|${statement.accountRef}|${r.reference}`) : byContent[k++],
      );
    }
    const first = !link.syncedThrough;
    let matched = new Map<number, string>();
    let unmatched = 0;
    if (full) {
      const today = localDay(now);
      const earliest = rows.reduce((m, r) => (r.day < m ? r.day : m), rows[0]?.day ?? from);
      const found = await this.matchExisting(link, store, rows, hashes, rows.map((_, i) => i), {
        since: earliest < from ? earliest : from,
      });
      matched = found.matched;
      // From the bank's first booking on: before it, the bank may just not go back that far.
      const covered = rows.length ? (earliest > from ? earliest : from) : null;
      unmatched = covered
        ? found.existing.filter((t) => t.day >= covered && t.day <= today && !found.taken.has(t.id)).length
        : 0;
      this.db.transaction((tx) => {
        for (const [i, id] of matched) {
          tx.update(finTransactions)
            .set({ importHash: hashes[i], source: "bank" })
            .where(and(eq(finTransactions.familyId, link.familyId), eq(finTransactions.id, id)))
            .run();
        }
      });
    } else {
      const floor = first ? from : link.syncedFrom;
      const onFloor = floor ? rows.flatMap((r, i) => (r.day <= floor ? [i] : [])) : [];
      if (onFloor.length) {
        const days = [...new Set(onFloor.map((i) => rows[i].day))];
        ({ matched } = await this.matchExisting(link, store, rows, hashes, onFloor, { days }));
      }
    }
    const keep = rows.flatMap((_, i) => (matched.has(i) ? [] : [i]));
    const outcome = await importTransactions(
      store,
      link.familyId,
      keep.map((i) => rows[i]),
      keep.map((i) => hashes[i]),
      { autoTransfers: true },
    );
    const last = statement.rows.reduce<string | null>((m, r) => (!m || r.day > m ? r.day : m), link.syncedThrough);
    const syncedFrom = full ? { syncedFrom: from } : first && last ? { syncedFrom: from } : {};
    const balance = statement.balanceCents;
    const known = balance !== undefined && Number.isSafeInteger(balance);
    const opening = this.db.transaction(
      (tx) => {
        tx.update(finBankLinks)
          .set({
            syncedThrough: last,
            ...syncedFrom,
            ...(known ? { bankBalanceCents: balance, bankBalanceAt: now } : {}),
            lastSyncAt: now,
            updatedAt: now,
          })
          .where(and(eq(finBankLinks.familyId, link.familyId), eq(finBankLinks.accountId, link.accountId)))
          .run();
        return full && known ? this.setOpening(tx, link, statement, balance) : null;
      },
      { behavior: "immediate" },
    );
    return {
      added: outcome.added,
      duplicates: outcome.duplicates.length + (full ? 0 : matched.size),
      transfers: outcome.transfers,
      splits: outcome.splits,
      ids: outcome.ids,
      ...(full ? { adopted: matched.size, unmatched } : {}),
      ...(opening ? { openingCents: opening } : {}),
    };
  }

  /** A full sync's opening balance, so that the account's balance is the bank's from the bank's
   *  first booking day on: the balance before the bank's first row (its balance now minus its
   *  rows) minus the account's transactions before that day (parts of split bookings aside, as
   *  in the balance). Worked out from the bank's rows, not the account's sum: the account may
   *  still hold duplicates (e.g. a CSV file's) among the bank's days; once they're deleted it
   *  matches the bank today too. Nothing without rows (no day to start from). */
  private setOpening(
    tx: Parameters<Parameters<Db["transaction"]>[0]>[0],
    link: LinkRow,
    statement: BankStatement,
    balanceCents: number,
  ): { from: number; to: number } | null {
    if (!statement.rows.length) return null;
    const firstDay = statement.rows.reduce((m, r) => (r.day < m ? r.day : m), statement.rows[0].day);
    const before = balanceCents - statement.rows.reduce((sum, r) => sum + r.amountCents, 0);
    const where = and(eq(finAccounts.familyId, link.familyId), eq(finAccounts.id, link.accountId));
    const account = tx.select({ openingCents: finAccounts.openingCents }).from(finAccounts).where(where).get();
    if (!account) return null;
    const earlier = Number(
      tx
        .select({ total: sql<number>`coalesce(sum(${finTransactions.amountCents}), 0)` })
        .from(finTransactions)
        .where(
          and(
            eq(finTransactions.familyId, link.familyId),
            eq(finTransactions.accountId, link.accountId),
            sql`${finTransactions.day} < ${firstDay}`,
            sql`${finTransactions.splitOf} is null`,
          ),
        )
        .get()?.total ?? 0,
    );
    const to = before - earlier;
    if (!Number.isSafeInteger(to) || Math.abs(to) > MAX_OPENING_CENTS) return null;
    tx.update(finAccounts).set({ openingCents: to }).where(where).run();
    return { from: account.openingCents, to };
  }

  /** Matches the bank's rows `indices` to the account's transactions (not parts of a split) on
   *  `days`, or from `since` on: each transaction stands for one bank row of its day and amount.
   *  A row whose import hash the family has already (imported before) takes its own transaction
   *  and is left to importTransactions (a duplicate); any other takes one of its day and amount,
   *  the one with its payee first. So a booking of a CSV file's last day isn't added twice, also
   *  not by a later sync reaching that day again (counted afresh each time), while one more
   *  booking of that day and amount is. `matched`: row → the other transaction it took;
   *  `taken`: every transaction taken; `existing`: those looked at. */
  private async matchExisting(
    link: LinkRow,
    store: DrizzleFinanceStore,
    rows: TransactionRow[],
    hashes: string[],
    indices: number[],
    where: { days: string[] } | { since: string },
  ) {
    const existing = this.db
      .select({
        id: finTransactions.id,
        day: finTransactions.day,
        amountCents: finTransactions.amountCents,
        payee: finTransactions.payee,
        importHash: finTransactions.importHash,
      })
      .from(finTransactions)
      .where(
        and(
          eq(finTransactions.familyId, link.familyId),
          eq(finTransactions.accountId, link.accountId),
          "days" in where ? inArray(finTransactions.day, where.days) : gte(finTransactions.day, where.since),
          sql`${finTransactions.splitOf} is null`,
        ),
      )
      .orderBy(asc(finTransactions.day), asc(finTransactions.createdAt), asc(sql`rowid`))
      .all();
    type Existing = (typeof existing)[number];
    const known = await store.existingImportHashes(link.familyId, indices.map((i) => hashes[i]));
    const keyOf = (day: string, cents: number) => `${day}|${cents}`;
    const pool = new Map<string, Existing[]>(); // day|amount → transactions not taken yet
    const byHash = new Map<string, Existing>();
    for (const t of existing) {
      const key = keyOf(t.day, t.amountCents);
      pool.set(key, [...(pool.get(key) ?? []), t]);
      if (t.importHash) byHash.set(t.importHash, t);
    }
    const taken = new Set<string>();
    const take = (t: Existing) => {
      const key = keyOf(t.day, t.amountCents);
      pool.set(key, pool.get(key)!.filter((x) => x !== t));
      taken.add(t.id);
    };
    const seen = new Set<string>();
    const others: number[] = [];
    for (const i of indices) {
      if (known.has(hashes[i]) || seen.has(hashes[i])) {
        const own = byHash.get(hashes[i]);
        if (own && !taken.has(own.id) && keyOf(own.day, own.amountCents) === keyOf(rows[i].day, rows[i].amount_cents)) take(own);
      } else others.push(i);
      seen.add(hashes[i]);
    }
    const fold = (s: string) => s.trim().toLowerCase();
    const matched = new Map<number, string>();
    for (const i of others) {
      const left = pool.get(keyOf(rows[i].day, rows[i].amount_cents)) ?? [];
      if (!left.length) continue;
      const t = left.find((x) => fold(x.payee) === fold(rows[i].payee)) ?? left[0];
      take(t);
      matched.set(i, t.id);
    }
    return { matched, taken, existing };
  }
}

function heldBy(runToken: string | null) {
  return runToken === null ? sql`${finBankSyncs.runToken} is null` : eq(finBankSyncs.runToken, runToken);
}
