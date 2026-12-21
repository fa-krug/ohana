// Tells the app's File Provider extensions that a family's files changed (phase 14), so Finder and
// the Files app show it within seconds. Files are changed by requests (the server) and by the
// worker, so nobody calls this: the worker compares the state of each family's files
// (`kb_files_state`: the counter every write raises, and the epoch, another one after a restore)
// with what each device's domain was told last (`push_file_domains.pushed`). Changes are gathered until none came for QUIET_MS, at most
// MAX_WAIT_MS. One push says "look again" for everything so far, so a device that couldn't be told
// (the relay limits it or can't be reached) is simply tried again later with the newest state.
//
// Who is told: the devices of the family's current members, the one that made the change included.
// The push holds nothing but the domain's random id (relay/README.md). A device the relay says is
// gone (or whose token it doesn't know) is forgotten: the app registers again at its next start.
// A relay older than file pushes (it refuses them) is asked again only after MAX_RETRY_MS, and
// said so once: the devices still find changes when they look on their own.

import { and, eq, ne, sql } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { familyMembers, kbFilesState, pushFileDevices, pushFileDomains } from "@/lib/db/schema";
import { getSecretBox } from "@/lib/secrets";
import { moduleEnabled } from "@/lib/server-info";
import { pushRelayUrl } from "./config";
import { type RelayFilesClient, type RelayFilesMessage, answersOf, fetchRelay } from "./relay";

/** A family's changes are pushed once none came for this long … */
export const QUIET_MS = 3000;
/** … but at the latest this long after the first (an import goes on for minutes; the relay
 *  takes 500 a day for a device). */
export const MAX_WAIT_MS = 30_000;
/** How long a device that couldn't be told waits: doubled with every failure, up to the most. */
export const RETRY_MS = 30_000;
export const MAX_RETRY_MS = 60 * 60_000;

/** A device's domain that wasn't told of the family's newest change. */
interface Due {
  tokenId: string;
  familyId: string;
  domainId: string;
  /** Sealed; another one means the device registered again. */
  relayToken: string;
  state: string;
}

/** The state of a family's files as `push_file_domains.pushed` keeps it. */
const STATE = sql<string>`${kbFilesState.epoch} || '.' || ${kbFilesState.change}`;

export interface FilesPushOptions {
  relay?: RelayFilesClient;
  /** The relay URL (tests); else the settings' relay. */
  relayUrl?: string | null;
}

/** The worker's loop: every tick one cheap query finds the domains that are behind; those whose
 *  family has come to rest are pushed WITHOUT awaiting, one round at a time. What it remembers
 *  (since when a family changes, whom to try again when) may be lost with the worker. */
export class FilesPushRunner {
  private readonly changing = new Map<string, { state: string; first: number; last: number }>();
  private readonly waiting = new Map<string, { relayToken: string; failures: number; until: number }>();
  /** A relay that doesn't take file pushes: not before `until`. */
  private unsupported: { relayUrl: string; until: number } | null = null;
  private round: Promise<void> | null = null;
  private stopped = false;

  constructor(
    private readonly db: Db,
    private readonly opts: FilesPushOptions = {},
  ) {}

  /** Starts a round when something is due; says whether it did. Never throws. */
  tick(now = new Date()): boolean {
    if (this.stopped || this.round || !moduleEnabled("knowledge")) return false;
    const relayUrl = this.opts.relayUrl === undefined ? pushRelayUrl() : this.opts.relayUrl;
    if (!relayUrl) return false;
    const old = this.unsupported;
    if (old && old.relayUrl === relayUrl && old.until > now.getTime()) return false;
    try {
      const due = this.due(now.getTime());
      if (due.length === 0) return false;
      this.round = this.push(relayUrl, due, now)
        .catch((e) => console.error("[push] files:", e))
        .finally(() => {
          this.round = null;
        });
      return true;
    } catch (e) {
      console.error("[push] files:", e);
      return false;
    }
  }

  /** Waits for the running round. */
  async idle(): Promise<void> {
    await this.round;
  }

  /** Stops; a round that is running has `ms` to end. */
  async stop(ms: number): Promise<void> {
    this.stopped = true;
    if (!this.round) return;
    let timer: NodeJS.Timeout | undefined;
    await Promise.race([this.round, new Promise<void>((resolve) => (timer = setTimeout(() => resolve(), ms)))]);
    clearTimeout(timer);
  }

  /** The domains to push to now: behind, not waiting to be tried again, the family at rest. */
  private due(at: number): Due[] {
    const behind = this.db
      .select({
        tokenId: pushFileDomains.tokenId,
        familyId: pushFileDomains.familyId,
        domainId: pushFileDomains.domainId,
        relayToken: pushFileDevices.relayToken,
        state: STATE,
      })
      .from(pushFileDomains)
      .innerJoin(pushFileDevices, eq(pushFileDevices.tokenId, pushFileDomains.tokenId))
      .innerJoin(
        familyMembers,
        and(eq(familyMembers.familyId, pushFileDomains.familyId), eq(familyMembers.userId, pushFileDevices.userId)),
      )
      .innerJoin(kbFilesState, eq(kbFilesState.familyId, pushFileDomains.familyId))
      .where(ne(STATE, pushFileDomains.pushed))
      .all()
      .filter((d) => {
        const wait = this.waiting.get(d.tokenId);
        return !wait || wait.relayToken !== d.relayToken || wait.until <= at;
      });

    const states = new Map(behind.map((d) => [d.familyId, d.state]));
    for (const id of this.changing.keys()) if (!states.has(id)) this.changing.delete(id);
    const ready = new Set<string>();
    for (const [familyId, state] of states) {
      const seen = this.changing.get(familyId) ?? { state, first: at, last: at };
      if (seen.state !== state) Object.assign(seen, { state, last: at });
      this.changing.set(familyId, seen);
      if (at - seen.last >= QUIET_MS || at - seen.first >= MAX_WAIT_MS) ready.add(familyId);
    }
    for (const id of ready) this.changing.delete(id);
    return behind.filter((d) => ready.has(d.familyId));
  }

  private async push(relayUrl: string, due: Due[], now: Date): Promise<void> {
    const box = getSecretBox();
    const sendable: { due: Due; msg: RelayFilesMessage }[] = [];
    for (const d of due) {
      try {
        sendable.push({ due: d, msg: { relayToken: box.open(d.relayToken), domain: d.domainId } });
      } catch {
        // Sealed with a key this server no longer has: useless, the app registers again.
        this.forget(d);
      }
    }
    if (sendable.length === 0) return;

    const answers = await answersOf(sendable.length, () =>
      (this.opts.relay ?? fetchRelay).sendFiles(relayUrl, sendable.map((s) => s.msg)),
    );

    if (answers.some((a) => a?.status === "unsupported")) {
      if (this.unsupported?.relayUrl !== relayUrl) {
        console.warn(`[push] relay ${relayUrl} doesn't take file pushes (update it); asking again in an hour`);
      }
      this.unsupported = { relayUrl, until: now.getTime() + MAX_RETRY_MS };
      return;
    }
    if (this.unsupported?.relayUrl === relayUrl) {
      console.info(`[push] relay ${relayUrl} takes file pushes now`);
      this.unsupported = null;
    }

    const failed = new Map<string, { relayToken: string; retryAfter: number }>();
    sendable.forEach(({ due: d }, i) => {
      const { status, retryAfter = 0 } = answers[i] ?? { status: "error" };
      if (status === "ok") {
        this.db
          .update(pushFileDomains)
          .set({ pushed: d.state })
          .where(
            and(
              eq(pushFileDomains.tokenId, d.tokenId),
              eq(pushFileDomains.familyId, d.familyId),
              eq(pushFileDomains.domainId, d.domainId),
            ),
          )
          .run();
        this.note(d, { lastSentAt: now, lastError: null });
      } else if (status === "gone" || status === "invalid") {
        this.forget(d);
      } else {
        this.note(d, { lastError: status });
        failed.set(d.tokenId, {
          relayToken: d.relayToken,
          retryAfter: Math.max(retryAfter, failed.get(d.tokenId)?.retryAfter ?? 0),
        });
      }
    });

    for (const { due: d } of sendable) if (!failed.has(d.tokenId)) this.waiting.delete(d.tokenId);
    for (const [tokenId, { relayToken, retryAfter }] of failed) {
      const failures = (this.waiting.get(tokenId)?.failures ?? 0) + 1;
      const backoff = Math.min(RETRY_MS * 2 ** (failures - 1), MAX_RETRY_MS);
      this.waiting.set(tokenId, { relayToken, failures, until: now.getTime() + Math.max(backoff, retryAfter * 1000) });
    }
    if (failed.size > 0) console.warn(`[push] ${failed.size} devices couldn't be told of changed files`);
  }

  /** Writes to the device unless it registered again meanwhile. */
  private note(d: Due, values: { lastSentAt?: Date; lastError: string | null }): void {
    this.db.update(pushFileDevices).set(values).where(this.asSent(d)).run();
  }

  private forget(d: Due): void {
    this.db.delete(pushFileDevices).where(this.asSent(d)).run();
    this.waiting.delete(d.tokenId);
  }

  private asSent(d: Due) {
    return and(eq(pushFileDevices.tokenId, d.tokenId), eq(pushFileDevices.relayToken, d.relayToken));
  }
}
