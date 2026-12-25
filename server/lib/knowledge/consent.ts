// Whether the family's documents may go to its AI provider: only once an editor agreed, naming the
// provider (PUT /ai/documents, `ai_settings.documents_consent_host`), and only while that is still
// the provider: with another `base_url` they are asked again. Until then nothing of the knowledge
// base is sent: no cards, no page scans, no knowledge tools in a chat, and what an earlier chat
// read is left out of it (lib/assistant/documents.ts). Everything that sends documents asks
// `documentsAllowed`, right before it sends as well: consent may be withdrawn meanwhile.
//
// `kb_folders.ai_scans` is no consent: older apps turn it on by themselves.

import { and, eq, exists, inArray, isNotNull, ne } from "drizzle-orm";
import { HttpError } from "@/lib/api/http";
import type { Db } from "@/lib/db";
import { aiSettings, kbDocuments, kbPageScans } from "@/lib/db/schema";
import { familyNames } from "@/lib/families/people";
import { moduleEnabled } from "@/lib/server-info";
import { deleteScanFiles, takeScans } from "./scan-files";

export const DOCUMENTS_NOT_ALLOWED = "No editor has allowed the family's AI to read the documents (Settings > Knowledge)";

export interface DocumentsConsent {
  /** The family's AI is set up and the server has the assistant on. */
  ready: boolean;
  /** The provider: the host (with a port of its own) of the AI's base URL; null without one. */
  host: string | null;
  /** An editor agreed to this very provider. */
  allowed: boolean;
  /** When and who (an account's id, null once it is gone); null while not allowed. */
  at: Date | null;
  byId: string | null;
}

/** The provider an AI base URL stands for, as the consent names it. */
export function providerHost(baseUrl: string): string | null {
  try {
    return new URL(baseUrl).host || null;
  } catch {
    return null;
  }
}

type Row = Pick<
  typeof aiSettings.$inferSelect,
  "baseUrl" | "model" | "documentsConsentHost" | "documentsConsentAt" | "documentsConsentById"
>;

function consentOf(row: Row | undefined): DocumentsConsent {
  const host = row ? providerHost(row.baseUrl) : null;
  const allowed = host !== null && row!.documentsConsentHost === host;
  return {
    ready: moduleEnabled("assistant") && !!row?.baseUrl && !!row.model,
    host,
    allowed,
    at: allowed ? row!.documentsConsentAt : null,
    byId: allowed ? row!.documentsConsentById : null,
  };
}

export function documentsConsent(db: Pick<Db, "select">, familyId: string): DocumentsConsent {
  return consentOf(db.select().from(aiSettings).where(eq(aiSettings.familyId, familyId)).get());
}

/** Whether the family's documents may go to its AI now; `host`: the provider a request is about to
 *  go to, when it was read before (it may have been changed since). */
export function documentsAllowed(db: Pick<Db, "select">, familyId: string, host?: string | null): boolean {
  const c = documentsConsent(db, familyId);
  return c.ready && c.allowed && (host === undefined || host === c.host);
}

/** The families whose documents may go to their AI (the runners' ticks). */
export function familiesAllowed(db: Pick<Db, "select">): string[] {
  return db
    .select()
    .from(aiSettings)
    .where(and(isNotNull(aiSettings.documentsConsentHost), ne(aiSettings.baseUrl, "")))
    .all()
    .filter((row) => {
      const c = consentOf(row);
      return c.ready && c.allowed;
    })
    .map((row) => row.familyId);
}

/** GET /ai/settings `documents`: `by` is the member's name, null when they left. */
export function consentDto(db: Db, familyId: string) {
  const { host, allowed, at, byId } = documentsConsent(db, familyId);
  const by = byId ? (familyNames(db, familyId).find((p) => p.id === byId)?.name ?? null) : null;
  return { providerHost: host, documents: { allowed, at: at?.toISOString() ?? null, by } };
}

/** An editor agrees that the documents go to the provider `host` (409 unless it is the current
 *  one: they must have seen who gets them), or withdraws it. */
export function setDocumentsConsent(
  db: Db,
  familyId: string,
  userId: string,
  { allowed, host }: { allowed: boolean; host: string },
  now: Date,
): void {
  const dropped = db.transaction(
    (tx) => {
      const current = documentsConsent(tx, familyId);
      if (allowed) {
        if (current.host === null || current.host !== host.trim().toLowerCase()) {
          throw new HttpError(409, "The family's AI provider is another one now");
        }
        if (current.allowed) return [];
      }
      tx.update(aiSettings)
        .set(
          allowed
            ? { documentsConsentHost: current.host, documentsConsentAt: now, documentsConsentById: userId }
            : { documentsConsentHost: null, documentsConsentAt: null, documentsConsentById: null },
        )
        .where(eq(aiSettings.familyId, familyId))
        .run();
      return allowed ? [] : takeWork(tx, familyId);
    },
    { behavior: "immediate" },
  );
  deleteScanFiles(dropped);
}

/** The documents may no longer go to the AI: what was on its way there stops. */
export function stopDocumentsWork(db: Db, familyId: string): void {
  deleteScanFiles(db.transaction((tx) => takeWork(tx, familyId), { behavior: "immediate" }));
}

/** Deletes the open page scans (their pictures' paths, to delete after the transaction) and takes
 *  the running cards' leases, so their runs end and write nothing. The cards wait, pending; the
 *  scans' documents count as not checked, so a device sends their pages again after a consent. */
function takeWork(tx: Pick<Db, "select" | "update" | "delete">, familyId: string): string[] {
  const open = and(eq(kbPageScans.familyId, familyId), inArray(kbPageScans.status, ["waiting", "running"]));
  tx.update(kbDocuments)
    .set({ scansChecked: false })
    .where(
      and(
        eq(kbDocuments.familyId, familyId),
        exists(tx.select({ page: kbPageScans.page }).from(kbPageScans).where(and(open, eq(kbPageScans.documentId, kbDocuments.id)))),
      ),
    )
    .run();
  tx.update(kbDocuments)
    .set({ cardRunToken: null, cardRunUntil: null, cardAttempts: 0 })
    .where(and(eq(kbDocuments.familyId, familyId), isNotNull(kbDocuments.cardRunToken)))
    .run();
  return takeScans(tx, open);
}
