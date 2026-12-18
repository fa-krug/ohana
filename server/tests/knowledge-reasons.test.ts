// The codes the stored reasons of documents, cards and page scans stand for (lib/knowledge/reasons.ts).

import { describe, expect, it } from "vitest";
import { AI_FAILED, AI_REFUSED } from "@/lib/assistant/provider";
import { REASON, indexingReason, reasonOf } from "@/lib/knowledge/reasons";

describe("the reasons of the knowledge base", () => {
  it("have a code each", () => {
    for (const text of Object.values(REASON)) expect(reasonOf(text)).toEqual({ code: expect.stringMatching(/^[a-z_]+$/) });
    expect(reasonOf(REASON.cardInterrupted)).toEqual({ code: "interrupted" });
    expect(reasonOf(REASON.aiNotJson)).toEqual({ code: "ai_bad_answer" });
  });

  it("keep what the AI provider said, apart", () => {
    expect(reasonOf(`${AI_REFUSED}: 401 Incorrect API key: sk-…`)).toEqual({ code: "ai_refused", detail: "401 Incorrect API key: sk-…" });
    expect(reasonOf(`${AI_FAILED}: overloaded`)).toEqual({ code: "ai_refused", detail: "overloaded" });
  });

  it("have none for other sentences, but indexing then simply failed", () => {
    expect(reasonOf(null)).toBeNull();
    expect(reasonOf("Private addresses aren't allowed: 10.0.0.1")).toBeNull();
    expect(indexingReason(null)).toBeNull();
    expect(indexingReason("database is locked")).toEqual({ code: "failed" });
    expect(indexingReason(REASON.indexingTimeout)).toEqual({ code: "timeout" });
  });
});
