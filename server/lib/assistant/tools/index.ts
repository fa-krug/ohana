// The assistant's tool registry: every module's tools in one list. A module adds its own file
// (e.g. meals.ts) exporting `Record<string, Tool>` and spreads it into TOOLS.

import { ZodError } from "zod";
import { HttpError, objectOf } from "@/lib/api/http";
import { AuthError } from "@/lib/auth/errors";
import type { ToolSpec } from "../provider";
import { appleCalendarTools } from "./apple-calendar";
import { calendarTools } from "./calendar";
import { choreTools } from "./chores";
import { NeedsConfirmation, type Tool, type ToolContext, type ToolResult } from "./common";
import { financeTools } from "./finance";
import { appointmentTools } from "./appointments";
import { eventTools } from "./events";
import { generalTools } from "./general";
import { healthTools } from "./health";
import { knowledgeTools } from "./knowledge";
import { knowledgeFileTools } from "./knowledge-files";
import { knowledgePageTools } from "./knowledge-pages";
import { mealTools } from "./meals";
import { memoryTools } from "./memory";
import { noteTools } from "./notes";
import { photoTools } from "./photos";
import { reminderTools } from "./reminders";
import { scheduleTools } from "./schedule";
import { suggestionTools } from "./suggestions";
import { webTools } from "./web";
import { type ModuleName, moduleEnabled } from "@/lib/server-info";

export * from "./common";
export {
  type AppleCalendarEdit,
  type AppleCalendarOp,
  type AppleCalendarSnapshot,
  cleanAppleCalendar,
} from "./apple-calendar";
export { type NoteOp, type NotesEdit } from "./notes";
export { cleanReminders, type ReminderOp, type RemindersEdit, type RemindersSnapshot } from "./reminders";
export { type SuggestionOp, type SuggestionsEdit } from "./suggestions";
export { type MemoriesEdit, type MemoryOp } from "./memory";
export { type PagesRequest } from "./knowledge-pages";

export const TOOLS: Record<string, Tool> = {
  ...calendarTools,
  ...eventTools,
  ...scheduleTools,
  ...financeTools,
  ...mealTools,
  ...appointmentTools,
  ...choreTools,
  ...healthTools,
  ...knowledgeTools,
  ...knowledgeFileTools,
  ...knowledgePageTools,
  ...noteTools,
  ...generalTools,
  ...memoryTools,
  ...reminderTools,
  ...appleCalendarTools,
  ...suggestionTools,
  ...webTools,
  ...photoTools,
};

/** The module a tool belongs to, for servers that turn modules off (general tools: none). */
const TOOL_MODULE: Record<string, ModuleName> = Object.fromEntries([
  ...Object.keys(financeTools).map((n) => [n, "finance"]),
  ...Object.keys(mealTools).map((n) => [n, "meals"]),
  ...Object.keys(appointmentTools).map((n) => [n, "appointments"]),
  ...Object.keys(choreTools).map((n) => [n, "chores"]),
  ...Object.keys(healthTools).map((n) => [n, "health"]),
  ...Object.keys(knowledgeTools).map((n) => [n, "knowledge"]),
  ...Object.keys(knowledgeFileTools).map((n) => [n, "knowledge"]),
  ...Object.keys(knowledgePageTools).map((n) => [n, "knowledge"]),
  ...Object.keys(noteTools).map((n) => [n, "knowledge"]),
]);

/** The module a tool belongs to; undefined for the general ones. */
export const moduleOfTool = (name: string): ModuleName | undefined => TOOL_MODULE[name];

/** Whether a tool's module is on (the server's settings, `modules.disabled`). */
export function toolEnabled(name: string): boolean {
  const m = TOOL_MODULE[name];
  return !m || moduleEnabled(m);
}

interface ToolOptions {
  writes: boolean;
  search: boolean;
  reminders?: boolean;
  appleCalendar?: boolean;
  knowledge?: boolean;
  knowledgeNotes?: boolean;
  knowledgePages?: boolean;
  filesOnServer?: boolean;
  agent?: boolean;
}

/** When a chat gets the tools with each of these marks. */
const GIVEN: Record<Exclude<keyof Tool, "spec" | "run" | "waits">, (opts: ToolOptions) => boolean | undefined> = {
  write: (o) => o.writes,
  needsSearch: (o) => o.search,
  needsReminders: (o) => o.reminders,
  needsAppleCalendar: (o) => o.appleCalendar,
  needsKnowledge: (o) => o.knowledge,
  needsKnowledgeNotes: (o) => o.knowledgeNotes,
  needsKnowledgePages: (o) => o.knowledgeNotes || o.knowledgePages,
  needsFilesOnServer: (o) => o.filesOnServer,
  notForAgents: (o) => !o.agent,
};
const MARKS = Object.keys(GIVEN) as (keyof typeof GIVEN)[];

/** The tools for a chat: without writes if they're off, without search if it isn't set up,
 *  without the Reminders (Apple Calendar) tools unless the app sent the user's Reminders (device
 *  calendars), without the knowledge tools unless the user may use the knowledge base (members, a folder) and
 *  an editor allowed its documents to go to the AI provider,
 *  without the app's notes tool unless it has the family's knowledge folder linked, without
 *  looking at pages unless the app can get at the files (that folder, or `knowledgePages`), without
 *  the tools for files unless they are on the server, without those an agent token's turn may not
 *  use (`agent`), and without those of modules the server
 *  turned off. */
export function toolsFor(opts: ToolOptions): ToolSpec[] {
  return Object.values(TOOLS)
    .filter((t) => MARKS.every((mark) => !t[mark] || GIVEN[mark](opts)) && toolEnabled(t.spec.name))
    .map((t) => ({ type: "function", function: t.spec }));
}

/** A tool that only reads, so calls of it can run side by side (unknown ones fail right away). */
export function readsOnly(name: string): boolean {
  return !TOOLS[name]?.write && !TOOLS[name]?.waits && name !== "ask_user";
}

/** Runs a tool call; errors come back to the model as {"error": "..."} so it can react. */
export async function runTool(
  name: string,
  rawArgs: string,
  ctx: ToolContext,
  allowed: Set<string>,
): Promise<ToolResult & { ok: boolean }> {
  const tool = TOOLS[name];
  if (!tool || !allowed.has(name)) {
    return { ok: false, result: { error: `Unknown tool "${name}"` }, summary: name };
  }
  let args: Record<string, unknown>;
  try {
    args = rawArgs.trim() ? objectOf(JSON.parse(rawArgs), "arguments") : {};
  } catch {
    return { ok: false, result: { error: "The arguments must be a JSON object" }, summary: name };
  }
  try {
    return { ok: true, ...(await tool.run(args, ctx)) };
  } catch (err) {
    // The modules' own errors (AuthError of lib/meals and lib/appointments, zod's) are the
    // model's to read too.
    const known = err instanceof HttpError || err instanceof NeedsConfirmation || err instanceof AuthError;
    const message = known
      ? (err as Error).message
      : err instanceof ZodError
        ? `${err.issues[0]?.path.join(".") || "input"}: ${err.issues[0]?.message ?? "invalid"}`
        : "The tool failed";
    if (!known && !(err instanceof ZodError)) console.error(err);
    return {
      ok: false,
      result: {
        error: message,
        ...(err instanceof NeedsConfirmation ? { needsConfirmation: true } : {}),
      },
      summary: message,
    };
  }
}
