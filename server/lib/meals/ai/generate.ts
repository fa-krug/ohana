// Recipe generation with the family's AI settings (port of cookless's lib/ai/gemini.ts, which called
// Gemini's own API with the household's key): one chat completion against the family's
// OpenAI-compatible endpoint (lib/assistant/provider.ts), whose answer is checked by verify.ts. The
// recipes' photos: lib/assistant/images.ts.

import { HttpError } from "@/lib/api/http";
import type { NetOptions } from "@/lib/assistant/net";
import { type Provider, streamChat } from "@/lib/assistant/provider";
import { extractJson, type VerifiedRecipe, verifyRecipes } from "./verify";

export const TEXT_TIMEOUT_MS = 120_000;

/** Asks the model for recipes (a prompt from prompt.ts) and returns the valid ones. The
 *  generator wants ideas (temperature 0.9), the import a faithful copy (lower). */
export async function generateRecipeData(
  p: Provider,
  prompt: string,
  net: NetOptions,
  signal?: AbortSignal,
  { temperature = 0.9 }: { temperature?: number } = {},
): Promise<VerifiedRecipe[]> {
  const sig = AbortSignal.any([AbortSignal.timeout(TEXT_TIMEOUT_MS), ...(signal ? [signal] : [])]);
  let content = "";
  try {
    for await (const ev of streamChat(p, { messages: [{ role: "user", content: prompt }], temperature }, net, sig)) {
      if (ev.type === "done") content = ev.content;
    }
  } catch (err) {
    if (err instanceof HttpError) throw err;
    throw new HttpError(502, sig.aborted ? "The AI model took too long to answer" : "The AI request failed");
  }
  let recipes: VerifiedRecipe[];
  try {
    recipes = verifyRecipes(extractJson(content));
  } catch (err) {
    throw new HttpError(502, (err as Error).message);
  }
  return recipes;
}
