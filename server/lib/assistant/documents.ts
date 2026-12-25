// What a chat read from the family's documents, left out of a request to the model while no editor
// allows them to go to its provider (lib/knowledge/consent.ts): the consent was withdrawn, or the
// family has another provider by now. The chat itself keeps everything.

import { isPagesMessage, PAGES_HEAD } from "./page-images";
import type { ChatMessage } from "./provider";
import { moduleOfTool } from "./tools";

export const LEFT_OUT = "left out: the family's documents may not be sent to this AI provider (an editor can allow it in Settings > Knowledge)";
/** A source marker of the knowledge base: the answer rests on documents. */
const CITES = /\[\[\s*k:/;

/** The messages without the documents' contents: the knowledge tools' arguments and results, pages
 *  shown as pictures and answers citing documents. As many as before, in the same order. */
export function withoutDocuments(messages: ChatMessage[]): ChatMessage[] {
  const calls = new Set<string>();
  return messages.map((m): ChatMessage => {
    if (m.role === "tool") {
      return calls.has(m.tool_call_id ?? "") ? { ...m, content: JSON.stringify({ error: LEFT_OUT }) } : m;
    }
    if (isPagesMessage(m)) return { ...m, content: [{ type: "text", text: `${PAGES_HEAD}: ${LEFT_OUT}]` }] };
    if (m.role !== "assistant") return m;
    const cites = typeof m.content === "string" && CITES.test(m.content);
    const tools = m.tool_calls?.map((c) => {
      if (moduleOfTool(c.function.name) !== "knowledge") return c;
      calls.add(c.id);
      return { ...c, function: { ...c.function, arguments: "{}" } };
    });
    return { ...m, ...(cites ? { content: `(${LEFT_OUT})` } : {}), ...(tools ? { tool_calls: tools } : {}) };
  });
}
