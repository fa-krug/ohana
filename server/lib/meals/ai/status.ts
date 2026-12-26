// Whether the meals pages offer AI: recipe generation needs the family's assistant set up
// (endpoint and model), AI photos the family's image model (`canMakeImages`); none of it when the
// server turned the assistant off.

import { eq } from "drizzle-orm";
import { canMakeImages } from "@/lib/assistant/images";
import type { Db } from "@/lib/db";
import { aiSettings } from "@/lib/db/schema";
import { moduleEnabled } from "@/lib/server-info";

export function mealsAi(db: Db, familyId: string): { generate: boolean; photos: boolean } {
  // The assistant turned off on this server (the server's settings): no AI anywhere.
  if (!moduleEnabled("assistant")) return { generate: false, photos: false };
  const row = db
    .select({
      baseUrl: aiSettings.baseUrl,
      model: aiSettings.model,
      imageModel: aiSettings.imageModel,
      imageBaseUrl: aiSettings.imageBaseUrl,
    })
    .from(aiSettings)
    .where(eq(aiSettings.familyId, familyId))
    .get();
  if (!row) return { generate: false, photos: false };
  return {
    generate: !!(row.baseUrl && row.model),
    photos: canMakeImages(row),
  };
}
