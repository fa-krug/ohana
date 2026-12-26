// OpenRouter among the AI endpoints (lib/assistant/openrouter.ts): its lists of models, its images
// API and the errors it reports after a 200.

import { describe, expect, it } from "vitest";
import { generateImage } from "@/lib/assistant/images";
import { isOpenRouter } from "@/lib/assistant/openrouter";
import { completeOnce, listModels, UpstreamError } from "@/lib/assistant/provider";
import { net } from "@/lib/test/assistant";
import { MOCK_PNG } from "@/lib/test/mock-ai";

const provider = { baseUrl: "https://openrouter.ai/api/v1", apiKey: "sk-or-key", model: "maker/chat" };

/** The net options with an endpoint that answers `answer`, and the requests it got. */
function endpoint(answer: () => Response) {
  const calls: { url: string; key: string | null; body: unknown }[] = [];
  const fetch = (async (url: string | URL | Request, init?: RequestInit) => {
    calls.push({
      url: String(url),
      key: new Headers(init?.headers).get("authorization"),
      body: init?.body ? JSON.parse(String(init.body)) : null,
    });
    return answer();
  }) as typeof globalThis.fetch;
  return { calls, net: { ...net, fetch } };
}

describe("OpenRouter", () => {
  it("is known by its host", () => {
    expect(isOpenRouter(provider.baseUrl)).toBe(true);
    expect(isOpenRouter("https://eu.openrouter.ai/api/v1")).toBe(true);
    expect(isOpenRouter("https://notopenrouter.ai/api/v1")).toBe(false);
    expect(isOpenRouter("https://openrouter.ai.example.com/v1")).toBe(false);
    expect(isOpenRouter("")).toBe(false);
  });

  it("is asked for the models that chat with tools, by name", async () => {
    const t = endpoint(() => Response.json({ data: [{ id: "maker/chat", name: "Maker: Chat" }, { id: "a/plain" }] }));
    expect(await listModels(provider, t.net)).toEqual({
      models: ["a/plain", "maker/chat"],
      names: { "maker/chat": "Maker: Chat" },
      imagesOnly: false,
    });
    const url = new URL(t.calls[0].url);
    expect(url.pathname).toBe("/api/v1/models");
    expect(Object.fromEntries(url.searchParams)).toEqual({
      supported_parameters: "tools",
      endpoints: "/api/v1/chat/completions",
    });
    expect(t.calls[0].key).toBe("Bearer sk-or-key");
  });

  it("lists the models that make pictures, without those that only change one", async () => {
    const t = endpoint(() =>
      Response.json({
        data: [
          { id: "maker/photo", name: "Maker: Photo", supported_parameters: { input_references: { type: "range", min: 0, max: 4 } } },
          { id: "maker/cut-out", name: "Maker: Cut-out", supported_parameters: { input_references: { type: "range", min: 1, max: 1 } } },
          { id: "maker/plain", name: "Maker: Plain", supported_parameters: {} },
        ],
      }),
    );
    expect(await listModels(provider, t.net, true)).toEqual({
      models: ["maker/photo", "maker/plain"],
      names: { "maker/photo": "Maker: Photo", "maker/plain": "Maker: Plain" },
      imagesOnly: true,
    });
    expect(t.calls[0].url).toBe("https://openrouter.ai/api/v1/images/models");
  });

  it("makes a square picture without a size in pixels", async () => {
    const t = endpoint(() => Response.json({ data: [{ b64_json: MOCK_PNG, media_type: "image/png" }] }));
    const bytes = await generateImage(provider, "maker/photo", "A soup", t.net);
    expect(bytes.toString("base64")).toBe(MOCK_PNG);
    expect(t.calls).toEqual([
      {
        url: "https://openrouter.ai/api/v1/images/generations",
        key: "Bearer sk-or-key",
        body: { model: "maker/photo", prompt: "A soup", aspect_ratio: "1:1" },
      },
    ]);
  });

  it("fails when the provider behind it does in the middle of an answer", async () => {
    const error = { code: 502, message: "Provider disconnected" };
    const chunks = [
      { choices: [{ delta: { content: "Half an" } }] },
      { choices: [{ delta: { content: "" }, finish_reason: "error", error }] },
    ];
    const stream = endpoint(
      () =>
        new Response(": OPENROUTER PROCESSING\n\n" + chunks.map((c) => `data: ${JSON.stringify(c)}\n\n`).join("") + "data: [DONE]\n\n", {
          headers: { "content-type": "text/event-stream" },
        }),
    );
    const plain = endpoint(() => Response.json({ choices: [{ message: { content: "" }, error }] }));
    for (const t of [stream, plain]) {
      const failure = await completeOnce(provider, [{ role: "user", content: "Hi" }], 0, t.net).catch((e) => e);
      expect(failure).toBeInstanceOf(UpstreamError);
      // Its status says that trying again may help.
      expect(failure.upstreamStatus).toBe(502);
      expect(failure.message).toBe("The AI endpoint failed: Provider disconnected");
    }
  });
});
