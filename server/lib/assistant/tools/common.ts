// What every tool file shares: the shapes of a tool, its result and its context, the phrases
// of the change summaries, and the checks and limits the tools have in common (ported from
// family-planner's ai/tools.ts, which is split by module here: calendar.ts, finance.ts,
// general.ts, web.ts, reminders.ts, suggestions.ts, notes.ts; a module adds its own file and registers it
// in index.ts).

import { HttpError } from "@/lib/api/http";
import type { CalendarStore } from "@/lib/calendar/store";
import { isValidDate } from "@/lib/calendar/dates";
import type { Db } from "@/lib/db";
import type { FinanceStore } from "@/lib/finance/store";
import type { NetOptions } from "../net";
import type { ToolSpec } from "../provider";
import type { SearchProvider } from "../store";
import type { AppleCalendarEdit, AppleCalendarSnapshot } from "./apple-calendar";
import type { NotesEdit } from "./notes";
import type { RemindersEdit, RemindersSnapshot } from "./reminders";
import type { SuggestionsEdit } from "./suggestions";
import type { MemoriesEdit } from "./memory";
import type { PagesRequest } from "./knowledge-pages";

export interface UndoStep {
  method: "POST" | "PATCH" | "DELETE";
  path: string;
  body?: unknown;
}

export interface Change {
  kind: string; // entries | notes | types | categories | transactions | benchmark | …
  summary: string;
  undo: UndoStep[];
}

/** A question for the user (ask_user): the turn stops until they answer. */
export interface Question {
  question: string;
  options: string[];
  /** Several options can be picked (else one); the user can always write their own answer. */
  multiple: boolean;
}

export interface ToolResult {
  result: unknown;
  summary: string;
  change?: Change;
  question?: Question;
  /** A change of the user's Reminders (edit_reminders): the turn stops until they apply or
   *  decline it in the app. */
  reminders?: RemindersEdit;
  /** A change of the user's device calendars (edit_apple_calendar), the same way. */
  appleCalendar?: AppleCalendarEdit;
  /** Events, tasks and deadlines to add (suggest_items), the same way: the user picks which. */
  suggestions?: SuggestionsEdit;
  /** A change of the family's notes in the knowledge folder (edit_knowledge_notes), the same
   *  way: the app writes the files. */
  notes?: NotesEdit;
  /** Changes of the assistant's memory (edit_memories), the same way: the user confirms them,
   *  the app applies them through /ai/memories. */
  memories?: MemoriesEdit;
  /** A document's pages the assistant wants to look at (view_knowledge_pages), the same way: the
   *  app sends them (asking the user first unless the family's switch is on). */
  pages?: PagesRequest;
  /** The knowledge base's chunk ids the result gives as refs ("k:<id>"): the only ones the
   *  chat's answers may cite (recorded by the runner as the tool runs). */
  refs?: number[];
}

export interface ToolContext {
  /** The app's language, for the change summaries the user sees. */
  lang: "en" | "de";
  /** The calendar part of family-planner's Store, and its finance part. */
  calendar: CalendarStore;
  finance: FinanceStore;
  /** For tools of modules without a store interface (meals, appointments). */
  db: Db;
  familyId: string;
  /** The chat the turn is in: its folder keeps the pictures the photo tools work with. */
  chatId?: string;
  /** Who the turn is for (the chat's user): changes of meals and appointments are theirs. */
  userId?: string;
  /** The user's day (YYYY-MM-DD), for "this week" and "before June". */
  today?: string;
  /** The clock (tests set it). */
  now?: () => Date;
  /** Look-ups on the outside (Doctolib, jameda, the geocoder); tests pass fakes. */
  lookups?: Partial<Lookups>;
  net: NetOptions;
  search: { provider: Exclude<SearchProvider, "none">; key: string } | null;
  /** The user's Reminders as the app sent them with the latest message; undefined: the app
   *  can't reach them (no access on the device), and the Reminders tools are off. */
  reminders?: RemindersSnapshot;
  /** The user's device calendars (Apple Calendar) as the app sent them; undefined: no full
   *  calendar access on the device, and the Apple Calendar tools are off. */
  appleCalendar?: AppleCalendarSnapshot;
  /** The chat's user may use the family's knowledge base (a member, the module on, a folder
   *  set up) and an editor allowed its documents to go to the AI provider; else the knowledge
   *  tools are off. */
  knowledge?: boolean;
  /** The host the turn's model is at (lib/knowledge/consent.ts `providerHost`): the documents may
   *  go there only while that is the provider an editor agreed to. */
  aiHost?: string | null;
  /** The family's knowledge folder, when the app has it linked on this device (and the user may
   *  use the knowledge base): notes can be written into it; else edit_knowledge_notes is off. */
  knowledgeFolder?: string;
  /** The turn was asked for with an agent token (ChatContext.agent): what such a token may not do
   *  itself, its turns can't either. */
  agent?: boolean;
  /** The family's files are on the server (lib/knowledge/files/): the assistant lists and files
   *  them and writes notes there itself, instead of edit_knowledge_notes. */
  filesOnServer?: boolean;
  /** The app loads documents' files from the server: it can show the assistant their pages
   *  without a linked folder. */
  knowledgeFiles?: boolean;
  /** The model's context window in tokens (how many page images fit). */
  contextWindow?: number;
  signal?: AbortSignal;
}

/** What the appointment tools look up outside Ohana (lib/appointments; each with a timeout). */
export interface Lookups {
  doctolibSpecialities(query: string): Promise<{ slug: string; label: string }[]>;
  places(query: string): Promise<{ label: string; latitude: string; longitude: string }[]>;
}

export interface Tool {
  spec: ToolSpec["function"];
  write?: boolean;
  needsSearch?: boolean;
  /** Offered only when the app sent the user's Reminders (ToolContext.reminders). */
  needsReminders?: boolean;
  /** Offered only when the app sent the user's device calendars (ToolContext.appleCalendar). */
  needsAppleCalendar?: boolean;
  /** Offered only when the user may use the knowledge base (ToolContext.knowledge). */
  needsKnowledge?: boolean;
  /** Offered only when the family's files are in a knowledge folder the app has linked
   *  (ToolContext.knowledgeFolder, not filesOnServer): the notes tool whose files the app writes. */
  needsKnowledgeNotes?: boolean;
  /** Offered only when the app can get at the documents' files (ToolContext.knowledgeFolder or
   *  knowledgeFiles): view_knowledge_pages. */
  needsKnowledgePages?: boolean;
  /** Offered only when the family's files are on the server (ToolContext.filesOnServer). */
  needsFilesOnServer?: boolean;
  /** Never for a turn an agent token asked for (ToolContext.agent). */
  notForAgents?: boolean;
  /** It ends the step and waits for the app (never run beside other calls). */
  waits?: boolean;
  run(args: Record<string, unknown>, ctx: ToolContext): Promise<ToolResult>;
}

export const PHRASES = {
  en: {
    days: (n: number) => `${n} ${n === 1 ? "day" : "days"} changed`,
    notes: (n: number) => `${n} ${n === 1 ? "note" : "notes"} changed`,
    typeAdded: (name: string, year: number) => `Added the type “${name}” (${year})`,
    typeChanged: (name: string, year: number) => `Changed the type “${name}” (${year})`,
    typesCopied: (n: number, from: number, to: number) => `Copied ${n} types from ${from} to ${to}`,
    typesReordered: (year: number) => `Reordered the types of ${year}`,
    categoryAdded: (name: string) => `Added the category “${name}”`,
    categoryChanged: (name: string) => `Changed the category “${name}”`,
    transactions: (n: number) => `${n} ${n === 1 ? "transaction" : "transactions"} changed`,
    transfers: (n: number) => `${n} ${n === 1 ? "transfer" : "transfers"} combined`,
    splits: (n: number) => `${n} split ${n === 1 ? "booking" : "bookings"} combined`,
    benchmarkSet: "Set the statistic average",
    benchmarkCleared: "Removed the statistic average",
    insightsDismissed: (n: number) => `Marked ${n} ${n === 1 ? "finding" : "findings"} as fine`,
    insightsRestored: (n: number) => `Showing ${n} ${n === 1 ? "finding" : "findings"} again`,
  },
  de: {
    days: (n: number) => `${n} ${n === 1 ? "Tag" : "Tage"} geändert`,
    notes: (n: number) => `${n} ${n === 1 ? "Notiz" : "Notizen"} geändert`,
    typeAdded: (name: string, year: number) => `Art „${name}“ hinzugefügt (${year})`,
    typeChanged: (name: string, year: number) => `Art „${name}“ geändert (${year})`,
    typesCopied: (n: number, from: number, to: number) =>
      `${n} Arten von ${from} nach ${to} kopiert`,
    typesReordered: (year: number) => `Arten von ${year} neu sortiert`,
    categoryAdded: (name: string) => `Kategorie „${name}“ hinzugefügt`,
    categoryChanged: (name: string) => `Kategorie „${name}“ geändert`,
    transactions: (n: number) => `${n} ${n === 1 ? "Buchung" : "Buchungen"} geändert`,
    transfers: (n: number) => `${n} ${n === 1 ? "Umbuchung" : "Umbuchungen"} zusammengefasst`,
    splits: (n: number) => `${n} ${n === 1 ? "Aufteilung" : "Aufteilungen"} zusammengefasst`,
    benchmarkSet: "Statistischen Durchschnitt festgelegt",
    benchmarkCleared: "Statistischen Durchschnitt entfernt",
    insightsDismissed: (n: number) => `${n} ${n === 1 ? "Hinweis" : "Hinweise"} als in Ordnung markiert`,
    insightsRestored: (n: number) => `${n} ${n === 1 ? "Hinweis" : "Hinweise"} wieder angezeigt`,
  },
};

/** Changes that need the user's OK first; the model has to call again with confirmed: true. */
export const CONFIRM_DAYS = 31;
export const CONFIRM_TRANSACTIONS = 20;
export const MAX_RANGE_DAYS = 400;
export const MAX_PAGE_TEXT = 12000;
/** Characters of a tool result the model gets; longer ones are cut off. */
export const MAX_TOOL_RESULT = 16_000;
/** list_transactions: rows per call at most (fewer when they don't fit into MAX_TOOL_RESULT),
 *  and the characters of a description it shows. */
export const MAX_TX_ROWS = 500;
export const MAX_TX_DESCRIPTION = 100;
/** analyze_transactions: groups per call at most (fewer when they don't fit). */
export const MAX_GROUPS = 1000;
export const DEFAULT_GROUPS = 100;
/** analyze_transactions: analyses per call (queries), and characters of a query's label. */
export const MAX_QUERIES = 10;
export const MAX_LABEL = 60;
/** analyze_calendar: days per call at most (about ten years). */
export const MAX_ANALYZE_DAYS = 3700;
/** ask_user: options per question, and characters of the question and of an option. */
export const MAX_OPTIONS = 8;
export const MAX_QUESTION = 500;
export const MAX_OPTION = 150;
export const TX_COLUMNS = [
  "id",
  "date",
  "amount",
  "payee",
  "description",
  "categoryId",
  "accountId",
  "transferId",
  "splitOf",
  "note",
  "source",
];

export class NeedsConfirmation extends Error {}

export function needConfirm(args: Record<string, unknown>, what: string) {
  if (args.confirmed !== true) {
    throw new NeedsConfirmation(
      `${what} Ask the user to confirm first, then call this tool again with "confirmed": true.`,
    );
  }
}

export function range(args: Record<string, unknown>) {
  const { from, to } = args;
  if (!isValidDate(from) || !isValidDate(to)) {
    throw new HttpError(400, "from/to must be YYYY-MM-DD");
  }
  if (from > to) throw new HttpError(400, "from must not be after to");
  return { from: from as string, to: to as string };
}

export const yearOf = (day: string) => Number(day.slice(0, 4));

export function choices<T extends string>(
  v: unknown,
  allowed: readonly T[],
  field: string,
  max = allowed.length,
): T[] | undefined {
  if (v === undefined || v === null) return undefined;
  const list = Array.isArray(v) ? v : [v];
  const bad = list.find((x) => !allowed.includes(x as T));
  if (bad !== undefined) {
    throw new HttpError(400, `${field} can only hold ${allowed.join(", ")}`);
  }
  const out = [...new Set(list as T[])];
  if (out.length > max) throw new HttpError(400, `${field} takes at most ${max} values`);
  return out;
}

/** The first elements of `items` whose JSON, with `head`, stays below `max` characters (the tool
 *  result limit). */
export function fitting<T>(head: unknown, items: T[], max = MAX_TOOL_RESULT): T[] {
  let size = JSON.stringify(head).length + 60;
  const out: T[] = [];
  for (const item of items) {
    size += JSON.stringify(item).length + 1;
    if (size > max && out.length) break;
    out.push(item);
  }
  return out;
}

/** Money as the model reads it: every number under a key ending in "Cents" becomes the amount
 *  in the currency under the key without it ({amountCents: -300} → {amount: -3}), at any depth.
 *  Models read integer cents as whole units and answered 300,00 € for 3,00 €. */
export function inCurrency<T>(value: T): T {
  if (Array.isArray(value)) return value.map(inCurrency) as T;
  if (!value || typeof value !== "object") return value;
  const out: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(value)) {
    if (k.endsWith("Cents") && k.length > 5 && typeof v === "number") {
      out[k.slice(0, -5)] = v / 100;
    } else {
      out[k] = inCurrency(v);
    }
  }
  return out as T;
}

/** An amount the model gives in the currency (a number like -45.99, or such a string, also
 *  with a decimal comma) as integer cents; anything else is left for the API's own check. */
export function toCents(v: unknown, field: string): unknown {
  const n = typeof v === "string" && /^\s*[-+]?\d+([.,]\d+)?\s*$/.test(v)
    ? Number(v.replace(",", "."))
    : v;
  if (typeof n !== "number" || !Number.isFinite(n)) {
    throw new HttpError(400, `${field} must be a number in the currency, e.g. -45.99`);
  }
  const cents = Math.round(n * 100);
  if (Math.abs(n * 100 - cents) > 1e-6) {
    throw new HttpError(400, `${field} has more than 2 decimals`);
  }
  return cents;
}

/** `obj` with its amounts in the currency (`keys`: name in the currency → name in cents) as
 *  cents, for the API. An amount already given in cents is kept. */
export function centsOf(
  obj: Record<string, unknown>,
  keys: Record<string, string>,
): Record<string, unknown> {
  const out = { ...obj };
  for (const [k, cents] of Object.entries(keys)) {
    if (!(k in out)) continue;
    const v = out[k];
    delete out[k];
    if (v !== null && v !== undefined && out[cents] === undefined) out[cents] = toCents(v, k);
  }
  return out;
}


export const opsSchema = (item: Record<string, unknown>) => ({
  type: "object",
  properties: {
    ops: { type: "array", items: item, description: "Applied in order." },
    confirmed: {
      type: "boolean",
      description: "Set only after the user confirmed a big change you described to them.",
    },
  },
  required: ["ops"],
});

/** What the words of an edit summary are (see opsSummary). */
export interface EditWords<O extends { op: string }> {
  /** The thing an op changes, singular and plural. */
  noun: { en: [string, string]; de: [string, string] };
  /** The kinds of ops in the order a summary names them: [op, English verb, German verb]. */
  verbs: [O["op"], string, string][];
  /** The name of an op's thing (its new title for an add). */
  name(op: O): string;
  /** Where an op's thing is (or goes to): an add names it ("to Groceries"). */
  target(op: O): { id: string; title: string };
}

/** What the card of an edit of the user's device data says it does: one op by name ("Add
 *  “Bread” to Groceries", "„Brot“ zu Groceries hinzufügen"), several by counts ("Add 3
 *  reminders to Groceries", "Change 2 events, delete 1 event"). */
export function opsSummary<O extends { op: string }>(ops: O[], lang: "en" | "de", words: EditWords<O>): string {
  const de = lang === "de";
  const only = ops.every((o) => o.op === ops[0].op) ? ops[0] : null;
  const target = words.target(ops[0]);
  const sameTarget = ops.every((o) => words.target(o).id === target.id);
  const to = (kind: string) => (kind === "add" && only && sameTarget ? (de ? ` zu ${target.title}` : ` to ${target.title}`) : "");
  const cap = (s: string) => s.charAt(0).toUpperCase() + s.slice(1);
  if (only && ops.length === 1) {
    const [, en, deVerb] = words.verbs.find(([kind]) => kind === only.op)!;
    const name = words.name(only);
    return de ? `„${name}“${to(only.op)} ${deVerb}` : `${cap(en)} “${name}”${to(only.op)}`;
  }
  const [one, many] = words.noun[lang];
  const things = (k: number) => `${k} ${k === 1 ? one : many}`;
  const parts: string[] = [];
  for (const [kind, en, deVerb] of words.verbs) {
    const k = ops.filter((o) => o.op === kind).length;
    if (k) parts.push(de ? `${things(k)}${to(kind)} ${deVerb}` : `${en} ${things(k)}${to(kind)}`);
  }
  return cap(parts.join(", "));
}
