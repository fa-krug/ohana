// Making pictures with the family's AI settings, for whatever module wants one (today the recipes'
// photos, lib/meals/ai): `ai_settings.image_model` at an endpoint of its own (`image_base_url`) or the
// assistant's; `familyImageModel` in routes.ts has both with the key. The endpoint's images API
// (POST {base}/images/generations); for Gemini's (generativelanguage.googleapis.com) and a Gemini
// image model its native generateContent instead: its OpenAI-compatible images API serves only
// Imagen models, not gemini-*-image. OpenRouter's takes a shape, not a size (openrouter.ts).

import { HttpError } from "@/lib/api/http";
import { type NetOptions, readLimited, safeFetch } from "./net";
import { isOpenRouter, openRouterImage } from "./openrouter";
import type { Provider } from "./provider";

export const IMAGE_TIMEOUT_MS = 90_000;
const MAX_IMAGE_RESPONSE = 30_000_000;

/** Whether the family can make pictures: a model, and an endpoint of its own, else the assistant's
 *  once that is set up. */
export function canMakeImages(row: { imageModel: string; imageBaseUrl: string; baseUrl: string; model: string }): boolean {
  return !!row.imageModel && (!!row.imageBaseUrl || !!(row.baseUrl && row.model));
}

/** True for Google's Gemini API (its OpenAI-compatible base URL included). */
export function isGeminiEndpoint(baseUrl: string): boolean {
  try {
    return new URL(baseUrl).hostname === "generativelanguage.googleapis.com";
  } catch {
    return false;
  }
}

async function json(res: Response, what: string): Promise<Record<string, any>> { // eslint-disable-line @typescript-eslint/no-explicit-any
  const text = await readLimited(res, MAX_IMAGE_RESPONSE).catch(() => "");
  if (!res.ok) {
    let message = text.slice(0, 300);
    try {
      const data = JSON.parse(text);
      message = data?.error?.message ?? data?.message ?? message;
    } catch {
      // not JSON
    }
    throw new HttpError(502, `${what}: ${res.status} ${String(message).slice(0, 300)}`.trim());
  }
  try {
    return JSON.parse(text);
  } catch {
    throw new HttpError(502, `${what}: no JSON answer`);
  }
}

/** A picture for the prompt as image bytes, made by `model`. */
export async function generateImage(
  p: Provider,
  model: string,
  prompt: string,
  net: NetOptions,
  signal?: AbortSignal,
): Promise<Buffer> {
  if (!model) throw new HttpError(400, "No image model is set (Settings → AI)");
  const init = { signal, timeoutMs: IMAGE_TIMEOUT_MS };
  if (isGeminiEndpoint(p.baseUrl) && /^(models\/)?gemini/i.test(model)) {
    // cookless's path: generateContent with an image answer.
    const name = model.replace(/^models\//, "");
    const res = await safeFetch(
      `https://generativelanguage.googleapis.com/v1beta/models/${encodeURIComponent(name)}:generateContent`,
      {
        ...init,
        method: "POST",
        headers: { "content-type": "application/json", "x-goog-api-key": p.apiKey },
        body: JSON.stringify({ contents: [{ parts: [{ text: prompt }] }], generationConfig: { responseModalities: ["Image"] } }),
      },
      net,
    );
    const data = await json(res, "Image generation failed");
    const parts: { inlineData?: { data?: string } }[] = data.candidates?.[0]?.content?.parts ?? [];
    const b64 = parts.find((x) => x?.inlineData?.data)?.inlineData?.data;
    if (!b64) throw new HttpError(502, "Image generation returned no image");
    return Buffer.from(b64, "base64");
  }
  const post = (b64: boolean) =>
    safeFetch(
      p.baseUrl.replace(/\/+$/, "") + "/images/generations",
      {
        ...init,
        method: "POST",
        headers: { "content-type": "application/json", ...(p.apiKey ? { authorization: `Bearer ${p.apiKey}` } : {}) },
        body: JSON.stringify(
          isOpenRouter(p.baseUrl)
            ? openRouterImage(model, prompt)
            : { model, prompt, n: 1, size: "1024x1024", ...(b64 ? { response_format: "b64_json" } : {}) },
        ),
      },
      net,
    );
  let res = await post(true);
  if (res.status === 400) {
    // Some models (gpt-image-1) refuse response_format and answer with base64 anyway.
    const text = await readLimited(res, 4000).catch(() => "");
    if (!/response_format/i.test(text)) throw new HttpError(502, `Image generation failed: 400 ${text.slice(0, 300)}`);
    res = await post(false);
  }
  const data = await json(res, "Image generation failed");
  const first = data.data?.[0] ?? {};
  if (typeof first.b64_json === "string" && first.b64_json) return Buffer.from(first.b64_json, "base64");
  if (typeof first.url === "string" && first.url) {
    const img = await safeFetch(first.url, init, net);
    if (!img.ok) throw new HttpError(502, `Image download failed: ${img.status}`);
    return Buffer.from(await img.arrayBuffer());
  }
  throw new HttpError(502, "Image generation returned no image");
}
