// Whether the meals pages offer AI: recipe generation needs the family's assistant set up
// (endpoint and model), AI photos an image model (Settings → AI) at the assistant's endpoint or
// one of their own; none of it when the server turned the assistant off.

import { eq } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { aiSettings } from "@/lib/db/schema";
import { moduleEnabled } from "@/lib/server-info";

/** Whether recipe photos have an endpoint: their own, else the assistant's once that is set up. */
export function hasImageEndpoint(imageBaseUrl: string, baseUrl: string, model: string): boolean {
  return !!imageBaseUrl || !!(baseUrl && model);
}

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
    photos: !!row.imageModel && hasImageEndpoint(row.imageBaseUrl, row.baseUrl, row.model),
  };
}
