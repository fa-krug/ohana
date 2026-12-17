// Why a document couldn't be indexed, its card not made or a page not read: the sentences the runners
// store (`error`, `card_error`, the scans' `error`), and the code each one stands for, by which the app
// says it in its own language. A code is worked out from the stored sentence when a document is
// answered; what isn't one of these has none (the app then shows the sentence as it is).

import { AI_FAILED, AI_REFUSED } from "@/lib/assistant/provider";

export const REASON = {
  indexingTimeout: "Indexing took too long",
  indexingInterrupted: "Indexing was interrupted",
  indexingFailed: "Indexing failed",
  cardTimeout: "Making the card took too long",
  cardInterrupted: "Making the card was interrupted",
  cardFailed: "Making the card failed",
  scanTimeout: "Reading the page took too long",
  scanInterrupted: "Reading the page was interrupted",
  scanFailed: "Reading the page failed",
  pictureGone: "The page's picture is gone",
  documentGone: "The document is gone",
  textTooLong: "The document's text would be too long",
  aiTimeout: "The AI model took too long to answer",
  aiUnreachable: "The AI endpoint couldn't be reached",
  aiNotJson: "The AI model's answer was not valid JSON",
  aiNoSummary: "The AI model's answer had no summary",
  aiEmpty: "The AI model's answer was empty",
  aiTooLong: "The AI model's answer was too long",
} as const;

/** Part of the API (docs/openapi.yaml): none is renamed, new ones may come. */
type Code =
  | "failed" | "timeout" | "interrupted" | "picture_gone" | "document_gone" | "text_too_long"
  | "ai_timeout" | "ai_unreachable" | "ai_bad_answer" | "ai_empty_answer" | "ai_long_answer" | "ai_refused";

export interface Reason {
  code: Code;
  /** What the AI provider said, with its status (`ai_refused` only). */
  detail?: string;
}

const CODES: Record<(typeof REASON)[keyof typeof REASON], Code> = {
  [REASON.indexingTimeout]: "timeout",
  [REASON.indexingInterrupted]: "interrupted",
  [REASON.indexingFailed]: "failed",
  [REASON.cardTimeout]: "timeout",
  [REASON.cardInterrupted]: "interrupted",
  [REASON.cardFailed]: "failed",
  [REASON.scanTimeout]: "timeout",
  [REASON.scanInterrupted]: "interrupted",
  [REASON.scanFailed]: "failed",
  [REASON.pictureGone]: "picture_gone",
  [REASON.documentGone]: "document_gone",
  [REASON.textTooLong]: "text_too_long",
  [REASON.aiTimeout]: "ai_timeout",
  [REASON.aiUnreachable]: "ai_unreachable",
  [REASON.aiNotJson]: "ai_bad_answer",
  [REASON.aiNoSummary]: "ai_bad_answer",
  [REASON.aiEmpty]: "ai_empty_answer",
  [REASON.aiTooLong]: "ai_long_answer",
};

const byText = new Map<string, Code>(Object.entries(CODES));

/** The reason a stored sentence gives; null for none, and for one without a code. */
export function reasonOf(text: string | null): Reason | null {
  if (!text) return null;
  const code = byText.get(text);
  if (code) return { code };
  const said = [AI_REFUSED, AI_FAILED].find((start) => text.startsWith(`${start}: `));
  return said ? { code: "ai_refused", detail: text.slice(said.length + 2) } : null;
}

/** An indexing failure's reason: whatever else went wrong inside the server is no more than "failed". */
export const indexingReason = (text: string | null): Reason | null => reasonOf(text) ?? (text ? { code: "failed" } : null);
