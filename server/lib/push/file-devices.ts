// The app devices whose File Provider extension is told when a family's files change (phase 14),
// one per API token: the app registers the extension's push token with the relay (kind
// `fileprovider`) and gives this server the relay's token and its domain of each family
// (PUT /api/v1/me/push/files). The pushes are lib/push/files.ts.

import { and, eq, inArray } from "drizzle-orm";
import { z } from "zod";
import type { Db } from "@/lib/db";
import { familyMembers, pushFileDevices, pushFileDomains } from "@/lib/db/schema";
import { getSecretBox } from "@/lib/secrets";
import { pushRegistrationSchema, requireRelay } from "./devices";

export const pushFilesSchema = z.object({
  relayToken: pushRegistrationSchema.shape.relayToken,
  /** Family id → the identifier of this device's domain for it, as the relay takes it. */
  domains: z
    .record(
      z.string().min(1).max(100),
      z.string().regex(/^[A-Za-z0-9_-]{1,64}$/, "a domain must be 1 to 64 of A-Z, a-z, 0-9, _ and -"),
    )
    .refine((d) => Object.keys(d).length <= 500, "at most 500 families"),
});

export interface PushFilesDto {
  registered: boolean;
  /** Family id → domain, of the families the account belongs to. */
  domains: Record<string, string>;
}

export function fileDeviceDto(db: Db, tokenId: string): PushFilesDto {
  const device = db.select().from(pushFileDevices).where(eq(pushFileDevices.tokenId, tokenId)).get();
  const rows = device ? db.select().from(pushFileDomains).where(eq(pushFileDomains.tokenId, tokenId)).all() : [];
  return { registered: !!device, domains: Object.fromEntries(rows.map((r) => [r.familyId, r.domainId])) };
}

/** Registers (or renews) the extension of an API token's device with all its domains. Families
 *  the account doesn't belong to (any more) are left out. A domain it already had keeps how far it
 *  was told; a new one is told once, should something have changed while it was being set up. */
export function registerFileDevice(
  db: Db,
  user: { id: string },
  tokenId: string,
  raw: unknown,
  now: Date,
): PushFilesDto {
  requireRelay();
  const input = pushFilesSchema.parse(raw);
  const relayToken = getSecretBox().seal(input.relayToken);
  db.transaction(
    (tx) => {
      const asked = Object.keys(input.domains);
      const families = asked.length
        ? tx
            .select({ id: familyMembers.familyId })
            .from(familyMembers)
            .where(and(eq(familyMembers.userId, user.id), inArray(familyMembers.familyId, asked)))
            .all()
            .map((f) => f.id)
        : [];
      const values = { relayToken, updatedAt: now, lastError: null };
      tx.insert(pushFileDevices)
        .values({ tokenId, userId: user.id, createdAt: now, ...values })
        .onConflictDoUpdate({ target: pushFileDevices.tokenId, set: values })
        .run();
      const before = new Map(
        tx
          .select()
          .from(pushFileDomains)
          .where(eq(pushFileDomains.tokenId, tokenId))
          .all()
          .map((d) => [d.familyId, d]),
      );
      tx.delete(pushFileDomains).where(eq(pushFileDomains.tokenId, tokenId)).run();
      for (const familyId of families) {
        const domainId = input.domains[familyId];
        const old = before.get(familyId);
        const pushed = old?.domainId === domainId ? old.pushed : "";
        tx.insert(pushFileDomains).values({ tokenId, familyId, domainId, pushed }).run();
      }
    },
    { behavior: "immediate" },
  );
  return fileDeviceDto(db, tokenId);
}

export function deleteFileDeviceOfToken(db: Db, tokenId: string): void {
  db.delete(pushFileDevices).where(eq(pushFileDevices.tokenId, tokenId)).run();
}
