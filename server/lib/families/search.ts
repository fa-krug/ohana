// One search across the family's modules (the app's search tab, ⌘K): recipes, calendar events
// and notes, transactions, appointment searches, chores, the people of the family and the
// asking user's assistant chats, and the knowledge base's documents (by name, path,
// tags and text). Every word of the query has to appear in an item (case and accents
// ignored, so "lasagne" finds "Lasagne", "muller" "Müller"). Turned-off modules are left out.
// A family's data is small enough to filter here rather than in SQL (SQLite's LIKE folds only
// ASCII).

import { and, eq, ne } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { addDays } from "@/lib/calendar/dates";
import { loadSeries, occurrencesOf, publicEvent, type Series } from "@/lib/calendar/events";
import { listChores } from "@/lib/chores/chores";
import {
  apptSearches,
  calNotes,
  chats,
  familyMembers,
  familyPeople,
  finCategories,
  finSettings,
  finTransactions,
  kbDocuments,
  recipes,
  users,
} from "@/lib/db/schema";
import { parseJsonArray } from "@/lib/knowledge/documents";
import { searchKnowledge, SEARCH_MAX_LIMIT as KNOWLEDGE_MAX_HITS } from "@/lib/knowledge/search";
import { normalizeForSearch } from "@/lib/meals/domain/recipes/search";
import { moduleEnabled } from "@/lib/server-info";

export const SEARCH_KINDS = ["recipe", "event", "note", "transaction", "search", "chore", "person", "chat", "knowledge"] as const;
export type SearchKind = (typeof SEARCH_KINDS)[number];

export interface SearchHit {
  kind: SearchKind;
  /** The item's id: a recipe's, an event's, a transaction's, a search's, a chore's, a chat's,
   *  a knowledge document's, a person's (an account's user id for a member); a note's is its
   *  day. */
  id: string;
  title: string;
  /** More of the item, joined with " · " (location and person, category, the email…). */
  detail: string;
  /** "YYYY-MM-DD": the event's, note's or transaction's day, a chore's next (else its day),
   *  the chat's last change, a document's date (its card's, else the file's last change). */
  day: string | null;
  /** An event's start or a chore's time ("HH:MM"), null all day. */
  time?: string | null;
  /** A transaction's amount (negative: money going out). */
  amountCents?: number;
  /** A person's: whether they have an account (a member) or not. */
  account?: boolean;
  /** A note's icon (an SF Symbol name), when it has one. */
  icon?: string;
  /** A knowledge document found by its text: the page of the best passage, and that passage's
   *  best part (plain text, "…" where it is cut). */
  page?: number;
  snippet?: string;
  /** A knowledge document's file on the server; null for one only in a folder linked on a device. */
  nodeId?: string | null;
}

export interface SearchResult {
  query: string;
  /** The family's currency, for the transactions' amounts. */
  currency: string;
  /** In `SEARCH_KINDS` order; per kind the best `limit`, then the ones nearest to `today`. */
  results: SearchHit[];
  /** How many more matched per kind than are listed. */
  more: Partial<Record<SearchKind, number>>;
}

export const SEARCH_MAX_QUERY = 100;
export const SEARCH_DEFAULT_LIMIT = 8;
export const SEARCH_MAX_LIMIT = 50;

/** Searches family `familyId` for `query` as `userId` (whose chats are searched); `knowledge`:
 *  the knowledge base too (the module on: the caller decides). */
export function searchFamily(
  db: Db,
  familyId: string,
  userId: string,
  query: string,
  { today, limit = SEARCH_DEFAULT_LIMIT, knowledge = false }: { today: string; limit?: number; knowledge?: boolean },
): SearchResult {
  const q = query.trim().slice(0, SEARCH_MAX_QUERY);
  const terms = normalizeForSearch(q).split(/\s+/).filter(Boolean);
  const currency = moduleEnabled("finance")
    ? (db.select({ c: finSettings.currency }).from(finSettings).where(eq(finSettings.familyId, familyId)).get()?.c ??
      "EUR")
    : "EUR";
  if (terms.length === 0) return { query: q, currency, results: [], more: {} };

  const phrase = terms.join(" ");
  const ranked = (hits: { hit: SearchHit; text: string[] }[]): SearchHit[] =>
    hits
      .flatMap(({ hit, text }) => {
        const score = scoreOf(hit, text, terms, phrase);
        return score > 0 ? [{ hit, score }] : [];
      })
      .sort((a, b) => b.score - a.score || distance(a.hit.day, today) - distance(b.hit.day, today))
      .map((s) => s.hit);

  const groups: Record<SearchKind, SearchHit[]> = {
    recipe: moduleEnabled("meals") ? ranked(recipeHits(db, familyId)) : [],
    event: ranked(eventHits(db, familyId, today)),
    note: ranked(noteHits(db, familyId)),
    transaction: moduleEnabled("finance") ? ranked(transactionHits(db, familyId)) : [],
    search: moduleEnabled("appointments") ? ranked(appointmentSearchHits(db, familyId)) : [],
    chore: moduleEnabled("chores") ? ranked(choreHits(db, familyId, today)) : [],
    person: ranked(personHits(db, familyId)),
    chat: moduleEnabled("assistant") ? ranked(chatHits(db, familyId, userId)) : [],
    knowledge: knowledge && moduleEnabled("knowledge") ? ranked(knowledgeHits(db, familyId, q)) : [],
  };
  const results: SearchHit[] = [];
  const more: Partial<Record<SearchKind, number>> = {};
  for (const kind of SEARCH_KINDS) {
    const hits = groups[kind];
    results.push(...hits.slice(0, limit));
    if (hits.length > limit) more[kind] = hits.length - limit;
  }
  return { query: q, currency, results, more };
}

/** 0: not every term is in the item (its title, detail or `text`). The title as the phrase 4,
 *  starting with it 3, holding every term 2, else 1. */
function scoreOf(hit: SearchHit, text: string[], terms: string[], phrase: string): number {
  const t = normalizeForSearch(hit.title);
  const all = normalizeForSearch([hit.title, hit.detail, ...text].join("\n"));
  if (!terms.every((term) => all.includes(term))) return 0;
  if (t === phrase) return 4;
  if (t.startsWith(phrase)) return 3;
  return terms.every((term) => t.includes(term)) ? 2 : 1;
}

/** Days between `day` and `today`; undated items last. */
function distance(day: string | null, today: string): number {
  if (!day) return Number.MAX_SAFE_INTEGER;
  return Math.abs(Date.parse(`${day}T00:00:00Z`) - Date.parse(`${today}T00:00:00Z`)) / 86_400_000;
}

const joined = (...parts: (string | null | undefined)[]) =>
  parts
    .map((p) => p?.trim())
    .filter(Boolean)
    .join(" · ");

/** The first line of a text, at most `max` characters. */
function line(s: string, max = 120): string {
  const first = s.trim().split("\n")[0]?.trim() ?? "";
  return first.length > max ? `${first.slice(0, max - 1)}…` : first;
}

function recipeHits(db: Db, familyId: string) {
  return db
    .select({ id: recipes.id, title: recipes.title, description: recipes.description })
    .from(recipes)
    .where(eq(recipes.familyId, familyId))
    .all()
    .map((r) => ({
      hit: { kind: "recipe" as const, id: r.id, title: r.title, detail: line(r.description), day: null },
      text: [r.description],
    }));
}

/** One hit per event (a series once): at its next occurrence from `today` on, else its last. */
function eventHits(db: Db, familyId: string, today: string) {
  return loadSeries(db, familyId).map((s) => {
    const e = s.rule ? shownOccurrence(s, today) : publicEvent(s.row);
    return {
      hit: {
        kind: "event" as const,
        id: s.row.id,
        title: s.row.title,
        detail: joined(s.row.location, s.row.person),
        day: e.date,
        time: e.start,
      },
      text: [s.row.location, s.row.person, s.row.note, ...s.overrides.flatMap((o) => [o.title, o.location, o.note])],
    };
  });
}

/** The series' next occurrence (still going on `today` or later), else its last one, else its
 *  first. */
function shownOccurrence(s: Series, today: string) {
  const next = occurrencesOf(s, today, addDays(today, NEXT_YEARS * 366), 50);
  const upcoming = next.sort((a, b) => a.date.localeCompare(b.date))[0];
  if (upcoming) return upcoming;
  const past = occurrencesOf(s, s.row.day, addDays(today, -1), 100_000);
  return past.sort((a, b) => a.date.localeCompare(b.date)).at(-1) ?? publicEvent(s.row);
}

/** How far ahead an event's next occurrence is looked for. */
const NEXT_YEARS = 10;

function noteHits(db: Db, familyId: string) {
  return db
    .select()
    .from(calNotes)
    .where(eq(calNotes.familyId, familyId))
    .all()
    .filter((n) => n.comment.trim())
    .map((n) => ({
      hit: { kind: "note" as const, id: n.day, title: line(n.comment), detail: "", day: n.day, ...(n.icon ? { icon: n.icon } : {}) },
      text: [n.comment],
    }));
}

function transactionHits(db: Db, familyId: string) {
  const categories = new Map(
    db
      .select({ id: finCategories.id, name: finCategories.name })
      .from(finCategories)
      .where(eq(finCategories.familyId, familyId))
      .all()
      .map((c) => [c.id, c.name]),
  );
  return db
    .select()
    .from(finTransactions)
    .where(eq(finTransactions.familyId, familyId))
    .all()
    .map((t) => {
      const category = t.categoryId ? categories.get(t.categoryId) : undefined;
      const title = t.payee.trim() || line(t.description) || line(t.note);
      return {
        hit: {
          kind: "transaction" as const,
          id: t.id,
          title,
          detail: joined(t.payee.trim() ? line(t.description) : "", category),
          day: t.day,
          amountCents: t.amountCents,
        },
        text: [t.description, t.note],
      };
    });
}

function appointmentSearchHits(db: Db, familyId: string) {
  return db
    .select({
      id: apptSearches.id,
      name: apptSearches.name,
      speciality: apptSearches.specialityLabel,
      jameda: apptSearches.jamedaSpecialityLabel,
      location: apptSearches.locationLabel,
    })
    .from(apptSearches)
    .where(eq(apptSearches.familyId, familyId))
    .all()
    .map((s) => ({
      hit: {
        kind: "search" as const,
        id: s.id,
        title: s.name,
        detail: joined(s.speciality || s.jameda, s.location),
        day: null,
      },
      text: [s.speciality, s.jameda, s.location],
    }));
}

/** A chore at its next due day (its own day once there is none), with who does it. */
function choreHits(db: Db, familyId: string, today: string) {
  return listChores(db, familyId, today).map((c) => ({
    hit: {
      kind: "chore" as const,
      id: c.id,
      title: c.title,
      detail: joined(c.assignee?.name, line(c.note)),
      day: c.next ?? c.day,
      time: c.time,
    },
    text: [c.note],
  }));
}

function personHits(db: Db, familyId: string) {
  const members = db
    .select({ id: users.id, name: users.name, email: users.email })
    .from(familyMembers)
    .innerJoin(users, eq(users.id, familyMembers.userId))
    .where(eq(familyMembers.familyId, familyId))
    .all()
    .map((m) => ({
      hit: {
        kind: "person" as const,
        id: m.id,
        title: m.name.trim() || m.email,
        detail: m.name.trim() ? m.email : "",
        day: null,
        account: true,
      },
      text: [m.email],
    }));
  const people = db
    .select({ id: familyPeople.id, name: familyPeople.name })
    .from(familyPeople)
    .where(eq(familyPeople.familyId, familyId))
    .all()
    .map((p) => ({
      hit: { kind: "person" as const, id: p.id, title: p.name, detail: "", day: null, account: false },
      text: [],
    }));
  return [...members, ...people];
}

function chatHits(db: Db, familyId: string, userId: string) {
  return db
    .select({ id: chats.id, title: chats.title, updatedAt: chats.updatedAt })
    .from(chats)
    .where(and(eq(chats.familyId, familyId), eq(chats.userId, userId)))
    .all()
    .filter((c) => c.title.trim())
    .map((c) => ({
      hit: {
        kind: "chat" as const,
        id: c.id,
        title: c.title,
        detail: "",
        day: c.updatedAt.toISOString().slice(0, 10),
      },
      text: [],
    }));
}

/** The knowledge base's documents (not the excluded), each with its best passage when its text
 *  matches (FTS, one per document); `ranked` keeps those holding every word in their name, path,
 *  tags, card summary and keywords or that passage. */
function knowledgeHits(db: Db, familyId: string, query: string) {
  const best = new Map<string, { page: number; text: string; snippet: string }>();
  for (const h of searchKnowledge(db, familyId, query, { limit: KNOWLEDGE_MAX_HITS })) {
    if (!best.has(h.documentId)) best.set(h.documentId, h);
  }
  return db
    .select({
      id: kbDocuments.id,
      nodeId: kbDocuments.nodeId,
      name: kbDocuments.name,
      path: kbDocuments.path,
      tags: kbDocuments.tags,
      summary: kbDocuments.summary,
      keywords: kbDocuments.keywords,
      docDate: kbDocuments.docDate,
      mtime: kbDocuments.mtime,
    })
    .from(kbDocuments)
    .where(and(eq(kbDocuments.familyId, familyId), ne(kbDocuments.status, "excluded"), eq(kbDocuments.trashed, false)))
    .all()
    .map((d) => {
      const tags = parseJsonArray<string>(d.tags) ?? [];
      const folder = d.path.includes("/") ? d.path.slice(0, d.path.lastIndexOf("/")) : "";
      const hit = best.get(d.id);
      return {
        hit: {
          kind: "knowledge" as const,
          id: d.id,
          nodeId: d.nodeId,
          title: d.name,
          detail: joined(folder, tags.join(", ")),
          day: d.docDate ?? (d.mtime > 0 ? new Date(d.mtime).toISOString().slice(0, 10) : null),
          ...(hit ? { page: hit.page, snippet: hit.snippet.replace(/\*\*/g, "") } : {}),
        },
        text: [d.path, ...tags, d.summary ?? "", ...(parseJsonArray<string>(d.keywords) ?? []), hit?.text ?? ""],
      };
    });
}
