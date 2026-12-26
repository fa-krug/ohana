// The assistant's routes under /api/v1/families/{id}/ai (family-planner's _shared/ai.ts):
// settings (keys stored sealed, never returned), the endpoint's model list, a connection test,
// the chats (chat-routes.ts; their turns run in the worker, see runner.ts), the assistant's
// memory (memories.ts), the consent for the family's documents (lib/knowledge/consent.ts), sorting
// transactions into categories and reading a scanned letter
// (letter.ts). Settings, documents, models,
// test, categorize and letter are for editors; viewers
// see whether the assistant is set up, and chat with the tools that only read.
//
// Not ported: family-planner's POST /ai/chat (a turn of a chat the caller keeps, run in the
// request): Ohana's turns run in the worker only.

import type { Ctx, FamilyRoute } from "@/lib/api/family-api";
import { HttpError, json, NO_STORE, readBody } from "@/lib/api/http";
import { isValidDate } from "@/lib/calendar/dates";
import { DrizzleCalendarStore, type FamilyRow } from "@/lib/calendar/store";
import type { Db } from "@/lib/db";
import { familyNames } from "@/lib/families/people";
import { getRole } from "@/lib/families/roles";
import { benchmarkOf } from "@/lib/finance/benchmark";
import { applyTransactionOps } from "@/lib/finance/finance";
import { DrizzleFinanceStore, type TransactionRow } from "@/lib/finance/store";
import { type SecretBox, getSecretBox } from "@/lib/secrets";
import { eq } from "drizzle-orm";
import { families } from "@/lib/db/schema";
import { AGENT_TOKEN_NAME, AGENT_TOKEN_TTL_MS } from "@/lib/auth/token-scope";
import { createToken } from "@/lib/auth/tokens";
import { enabledModules } from "@/lib/server-info";
import { serverSettings } from "@/lib/settings/current";
import { buildAgentDoc, buildAgentPrompt } from "./agent";
import { mealTagNames } from "./tools/meals";
import type { Lookups } from "./tools/common";
import { matchSimilar, type Search, suggestCategories } from "./categorize";
import { type ChatContext, systemPrompt } from "./chat";
import { handleChats } from "./chat-routes";
import type { ChatEnv, RunnerEnv, Turn } from "./chats";
import { DEFAULT_WINDOW } from "./context";
import { retryFailedCards } from "@/lib/knowledge/documents";
import { hasFiles } from "@/lib/knowledge/files/items";
import { rootOf } from "@/lib/knowledge/files/tree";
import { moduleEnabled } from "@/lib/server-info";
import { getFolder } from "@/lib/knowledge/folders";
import { consentDto, documentsAllowed, documentsConsent, providerHost, setDocumentsConsent, stopDocumentsWork } from "@/lib/knowledge/consent";
import { knowledgeForUser } from "@/lib/knowledge/sources";
import { canMakeImages } from "./images";
import { letterInput, readLetter } from "./letter";
import { handleMemories, listMemories, memoriesForPrompt } from "./memories";
import { checkUrl, type NetOptions } from "./net";
import { contextWindow, listModels, type Provider, streamChat } from "./provider";
import {
  type AiSettingsRow,
  type AssistantStore,
  type ChatRow,
  DEFAULT_CHAT_LIMIT,
  DrizzleAssistantStore,
  SEARCH_PROVIDERS,
  type SearchProvider,
} from "./store";
import { trimChats } from "./retention";

export interface AiEnv extends ChatEnv {
  db: Db;
  /** Seals the stored keys (lib/secrets.ts); a function, as AUTH_SECRET is read at run time. */
  secrets: () => SecretBox;
  /** Requests to web pages and the search APIs: never to private addresses. */
  net: NetOptions;
  /** Requests to the family's AI endpoint: private addresses only when the server's settings allow it
   *  (e.g. a model on the home network). */
  modelNet: NetOptions;
  /** The appointment tools' look-ups (Doctolib, places); tests pass fakes. */
  lookups?: Partial<Lookups>;
  /** After a turn in the worker (default: the "assistant turn finished" notification). */
  turnEnded?: RunnerEnv["turnEnded"];
}

function homeAddressOf(db: Db, familyId: string): string | null {
  return db.select({ a: families.homeAddress }).from(families).where(eq(families.id, familyId)).get()?.a ?? null;
}

/** The app's AiEnv: the database, the app's SecretBox, the real network. */
export function defaultAiEnv(db: Db): AiEnv {
  return {
    db,
    store: new DrizzleAssistantStore(db),
    secrets: getSecretBox,
    net: { fetch: (...args) => fetch(...args) },
    modelNet: {
      fetch: (...args) => fetch(...args),
      // The settings' `services.aiAllowPrivateEndpoint`, read at each request.
      get allowPrivate() {
        return serverSettings().services.aiAllowPrivateEndpoint;
      },
    },
  };
}

/** The context windows a family can set (tokens); 0 finds it out (or takes DEFAULT_WINDOW). */
const MIN_WINDOW = 1000;
const MAX_WINDOW = 10_000_000;

/** How many chats each member may keep, as a family sets it. */
const MIN_CHAT_LIMIT = 5;
const MAX_CHAT_LIMIT = 1000;

/** Transactions one categorize request sends to the model. */
const MAX_CATEGORIZE = 200;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

function emptyRow(familyId: string): AiSettingsRow {
  return {
    family_id: familyId,
    base_url: "",
    model: "",
    api_key_enc: "",
    search_provider: "none",
    search_key_enc: "",
    allow_writes: true,
    context_window: 0,
    image_model: "",
    image_base_url: "",
    image_key_enc: "",
    chat_limit: DEFAULT_CHAT_LIMIT,
    updated_at: new Date().toISOString(),
  };
}

const hint = (key: string) => (key ? key.slice(-4) : "");

function openKey(env: AiEnv, sealed: string): string {
  if (!sealed) return "";
  try {
    return env.secrets().open(sealed);
  } catch {
    throw new HttpError(503, "The stored key can't be read anymore (ENCRYPTION_KEY or AUTH_SECRET changed?) – enter it again");
  }
}

function safeOpen(env: AiEnv, sealed: string): string {
  try {
    return openKey(env, sealed);
  } catch {
    return "";
  }
}

/** The settings as the app gets them: no keys, only their last four characters. Viewers see
 *  whether the assistant is set up, and that they can only read. Everyone sees who the provider is
 *  (`providerHost`) and whether an editor allowed the family's documents to go there. */
function publicSettings(env: AiEnv, row: AiSettingsRow, viewer = false) {
  const configured = !!(row.base_url && row.model);
  if (viewer) {
    return {
      configured,
      canEdit: false,
      model: row.model,
      allowWrites: false,
      chatLimit: row.chat_limit ?? DEFAULT_CHAT_LIMIT,
      serverReady: true,
      ...consentDto(env.db, row.family_id),
    };
  }
  return {
    configured,
    canEdit: true,
    baseUrl: row.base_url,
    model: row.model,
    hasKey: !!row.api_key_enc,
    keyHint: hint(safeOpen(env, row.api_key_enc)),
    searchProvider: row.search_provider,
    hasSearchKey: !!row.search_key_enc,
    searchKeyHint: hint(safeOpen(env, row.search_key_enc)),
    allowWrites: row.allow_writes,
    contextWindow: row.context_window ?? 0,
    imageModel: row.image_model ?? "",
    imageBaseUrl: row.image_base_url,
    hasImageKey: !!row.image_key_enc,
    imageKeyHint: hint(safeOpen(env, row.image_key_enc)),
    chatLimit: row.chat_limit ?? DEFAULT_CHAT_LIMIT,
    // Ohana always has a key to seal with (ENCRYPTION_KEY, else derived from AUTH_SECRET).
    serverReady: true,
    ...consentDto(env.db, row.family_id),
  };
}

async function loadRow(store: AssistantStore, familyId: string) {
  return (await store.getAiSettings(familyId)) ?? emptyRow(familyId);
}

async function cleanBaseUrl(v: unknown, env: AiEnv, field = "baseUrl"): Promise<string> {
  if (typeof v !== "string") throw new HttpError(400, `${field} must be a string`);
  const s = v.trim().replace(/\/+$/, "");
  if (!s) return "";
  if (s.length > 500) throw new HttpError(400, `${field} is too long`);
  return (await checkUrl(s, env.modelNet)).href.replace(/\/+$/, "");
}

function cleanKey(v: unknown, field: string): string {
  if (typeof v !== "string") throw new HttpError(400, `${field} must be a string`);
  const s = v.trim();
  if (s.length > 1000 || /\s/.test(s)) throw new HttpError(400, `${field} doesn't look like a key`);
  return s;
}

/** The route function for /families/{id}/ai/... (and /agent); null for anything else. */
export function handleAi(env: AiEnv): FamilyRoute {
  return (ctx) => {
    if (ctx.rest.length === 1 && ctx.rest[0] === "agent" && ctx.method === "GET") return agent(ctx);
    if (ctx.rest.length === 2 && ctx.rest[0] === "agent" && ctx.rest[1] === "token" && ctx.method === "POST") {
      return agentToken(ctx);
    }
    if (ctx.rest[0] !== "ai") return null;
    if (ctx.rest[1] === "chats") {
      return handleChats(ctx, env, async (familyId) => {
        const row = await env.store.getAiSettings(familyId);
        if (!row?.base_url || !row.model) throw new HttpError(400, "The AI assistant isn't set up yet");
      });
    }
    if (ctx.rest[1] === "memories") return handleMemories(ctx);
    if (ctx.rest.length !== 2) return null;
    switch (`${ctx.method} ${ctx.rest[1]}`) {
      case "GET settings":
        return getSettings(ctx, env);
      case "PUT settings":
        return putSettings(ctx, env);
      case "PUT documents":
        return putDocuments(ctx, env);
      case "POST models":
        return models(ctx, env);
      case "POST test":
        return test(ctx, env);
      case "POST categorize":
        return categorize(ctx, env);
      case "POST letter":
        return letter(ctx, env);
    }
    return Promise.reject(new HttpError(404, "Not found"));
  };
}

async function getSettings({ load }: Ctx, env: AiEnv) {
  const { family, access } = await load("view");
  return json(publicSettings(env, await loadRow(env.store, family.id), access !== "edit"), 200, NO_STORE);
}

/** PUT /ai/settings {baseUrl, apiKey ("" removes it), model, searchProvider, searchKey,
 *  allowWrites, contextWindow (tokens, 0: from the endpoint), imageModel (makes pictures, "" =
 *  none), imageBaseUrl (its own endpoint, "" = baseUrl) and its imageKey, chatLimit (chats each member keeps; lowering it deletes the older ones at once)}: only the fields given change; another baseUrl without an apiKey removes the key (imageBaseUrl and imageKey likewise). Saving lets the knowledge base's failed cards be made
 *  again. A baseUrl at another host ends the consent for the documents (PUT /ai/documents): what
 *  was on its way to the AI stops. */
async function putSettings({ req, load }: Ctx, env: AiEnv) {
  const { family } = await load("edit");
  const body = await readBody(req);
  const row = await loadRow(env.store, family.id);
  if (body.baseUrl !== undefined) {
    const baseUrl = await cleanBaseUrl(body.baseUrl, env);
    // The stored key belongs to its endpoint: another URL gets it only with the key again (else
    // an editor, who never sees the key, could send it to a server of their own).
    if (baseUrl !== row.base_url && body.apiKey === undefined) row.api_key_enc = "";
    row.base_url = baseUrl;
  }
  if (body.model !== undefined) {
    if (typeof body.model !== "string" || body.model.length > 200) {
      throw new HttpError(400, "model must be a string (max. 200)");
    }
    row.model = body.model.trim();
  }
  const seal = (v: unknown, field: string) => {
    const key = cleanKey(v, field);
    return key ? env.secrets().seal(key) : "";
  };
  if (body.apiKey !== undefined) row.api_key_enc = seal(body.apiKey, "apiKey");
  if (body.imageModel !== undefined) {
    if (typeof body.imageModel !== "string" || body.imageModel.length > 200) {
      throw new HttpError(400, "imageModel must be a string (max. 200)");
    }
    row.image_model = body.imageModel.trim();
  }
  if (body.imageBaseUrl !== undefined) {
    const imageBaseUrl = await cleanBaseUrl(body.imageBaseUrl, env, "imageBaseUrl");
    // As with baseUrl: the key stays with its endpoint.
    if (imageBaseUrl !== row.image_base_url) row.image_key_enc = "";
    row.image_base_url = imageBaseUrl;
  }
  if (body.imageKey !== undefined) {
    const sealed = seal(body.imageKey, "imageKey");
    if (sealed && !row.image_base_url) throw new HttpError(400, "imageKey needs an imageBaseUrl");
    row.image_key_enc = sealed;
  }
  if (body.searchKey !== undefined) row.search_key_enc = seal(body.searchKey, "searchKey");
  if (body.searchProvider !== undefined) {
    if (!SEARCH_PROVIDERS.includes(body.searchProvider as SearchProvider)) {
      throw new HttpError(400, `searchProvider must be one of ${SEARCH_PROVIDERS.join(", ")}`);
    }
    row.search_provider = body.searchProvider as SearchProvider;
  }
  if (body.allowWrites !== undefined) {
    if (typeof body.allowWrites !== "boolean") throw new HttpError(400, "allowWrites must be true or false");
    row.allow_writes = body.allowWrites;
  }
  if (body.contextWindow !== undefined) {
    const n = body.contextWindow;
    if (typeof n !== "number" || !Number.isInteger(n) || (n !== 0 && (n < MIN_WINDOW || n > MAX_WINDOW))) {
      throw new HttpError(400, `contextWindow must be 0 (automatic) or ${MIN_WINDOW} to ${MAX_WINDOW} tokens`);
    }
    row.context_window = n;
  }
  if (body.chatLimit !== undefined) {
    const n = body.chatLimit;
    if (typeof n !== "number" || !Number.isInteger(n) || n < MIN_CHAT_LIMIT || n > MAX_CHAT_LIMIT) {
      throw new HttpError(400, `chatLimit must be ${MIN_CHAT_LIMIT} to ${MAX_CHAT_LIMIT} chats`);
    }
    row.chat_limit = n;
  }
  row.updated_at = new Date().toISOString();
  const allowed = documentsConsent(env.db, family.id).allowed;
  await env.store.saveAiSettings(row);
  if (allowed && !documentsConsent(env.db, family.id).allowed) stopDocumentsWork(env.db, family.id);
  // A lower limit takes the members' older chats at once.
  trimChats(env.db, family.id, row.chat_limit);
  // The knowledge base's failed cards get another go: the settings may be fixed now.
  retryFailedCards(env.db, family.id);
  return json(publicSettings(env, row), 200, NO_STORE);
}

/** PUT /ai/documents {allowed, host}: an editor allows the family's documents (the knowledge
 *  base: summaries, page scans, the assistant's tools) to go to the AI provider `host` they were
 *  shown, 409 when that isn't the current one; `allowed: false` withdraws it (any host). Never an
 *  agent token's (token-scope.ts). */
async function putDocuments({ req, load, requireUser, now }: Ctx, env: AiEnv) {
  const { family } = await load("edit");
  const { allowed, host = "" } = await readBody(req);
  if (typeof allowed !== "boolean") throw new HttpError(400, "allowed must be true or false");
  if (typeof host !== "string" || (allowed && !host.trim())) throw new HttpError(400, "host must be the AI provider's host");
  setDocumentsConsent(env.db, family.id, requireUser().id, { allowed, host }, now);
  return json(publicSettings(env, await loadRow(env.store, family.id)), 200, NO_STORE);
}

async function provider(row: AiSettingsRow, env: AiEnv, override: Record<string, unknown> = {}): Promise<Provider> {
  const baseUrl = override.baseUrl !== undefined ? await cleanBaseUrl(override.baseUrl, env) : row.base_url;
  if (!baseUrl) throw new HttpError(400, "Enter the URL of an OpenAI-compatible API first");
  // The stored key only for the stored endpoint: another URL gets the key it comes with, or none.
  const apiKey = override.apiKey
    ? cleanKey(override.apiKey, "apiKey")
    : baseUrl === row.base_url ? openKey(env, row.api_key_enc) : "";
  return { baseUrl, apiKey, model: row.model };
}

/** The image model's endpoint: its own when one is set, else the assistant's. `override` as in
 *  `provider`: a stored key only ever goes to the endpoint it was stored for. */
async function imageProvider(row: AiSettingsRow, env: AiEnv, override: Record<string, unknown> = {}): Promise<Provider> {
  const baseUrl =
    override.baseUrl !== undefined ? await cleanBaseUrl(override.baseUrl, env) : row.image_base_url || row.base_url;
  const own = !override.apiKey && !!row.image_key_enc && baseUrl === row.image_base_url;
  if (own) return { baseUrl, apiKey: openKey(env, row.image_key_enc), model: row.model };
  return provider(row, env, { ...override, baseUrl });
}

/** The family's model for one-shot calls outside the chats (the meals' recipe generator): null
 *  while the assistant isn't set up. */
export async function familyModel(env: AiEnv, familyId: string): Promise<{ provider: Provider } | null> {
  const row = await env.store.getAiSettings(familyId);
  if (!row?.base_url || !row.model) return null;
  return { provider: await provider(row, env) };
}

/** The family's model for pictures of any kind (images.ts) and its endpoint: null without one. With
 *  an endpoint of its own it works without the assistant's. */
export async function familyImageModel(env: AiEnv, familyId: string): Promise<{ provider: Provider; model: string } | null> {
  const row = await env.store.getAiSettings(familyId);
  const set = row && { imageModel: row.image_model, imageBaseUrl: row.image_base_url, baseUrl: row.base_url, model: row.model };
  if (!row || !set || !canMakeImages(set)) return null;
  return { provider: await imageProvider(row, env), model: row.image_model };
}

/** `familyModel` for the knowledge base's documents (cards, page scans): null too while no editor
 *  allows them to go to that very provider. Asked right before each request. */
export async function documentsModel(env: AiEnv, familyId: string): Promise<{ provider: Provider } | null> {
  const model = await familyModel(env, familyId);
  return model && documentsAllowed(env.db, familyId, providerHost(model.provider.baseUrl)) ? model : null;
}

/** The web search the family set up, with its key; null without. */
function searchOf(row: AiSettingsRow, env: AiEnv): Search | null {
  return row.search_provider !== "none" && row.search_key_enc
    ? { provider: row.search_provider, key: openKey(env, row.search_key_enc) }
    : null;
}

/** POST /ai/models {baseUrl?, apiKey?, images?}: the endpoint's models and their names (the form
 *  can ask before saving); with `images: true` those of the image model's endpoint, asked with its
 *  stored key, only those that make pictures where the endpoint says (`imagesOnly`). */
async function models({ req, load }: Ctx, env: AiEnv) {
  const { family } = await load("edit");
  const body = await readBody(req);
  const row = await loadRow(env.store, family.id);
  const images = body.images === true;
  const p = await (images ? imageProvider(row, env, body) : provider(row, env, body));
  return json(await listModels(p, env.modelNet, images));
}

/** POST /ai/test: one short completion with the saved settings. */
async function test({ req, load }: Ctx, env: AiEnv) {
  const { family } = await load("edit");
  const row = await loadRow(env.store, family.id);
  const p = await provider(row, env);
  if (!p.model) throw new HttpError(400, "Pick a model first");
  let reply = "";
  const signal = AbortSignal.any([req.signal, AbortSignal.timeout(60_000)]);
  for await (const ev of streamChat(
    p,
    { messages: [{ role: "user", content: "Reply with the single word OK." }] },
    env.modelNet,
    signal,
  )) {
    if (ev.type === "done") reply = ev.content;
  }
  return json({ ok: true, model: p.model, reply: reply.trim().slice(0, 200) });
}

/** The tools' view of the family: its stores. */
function storesOf(env: AiEnv, familyId: string) {
  return {
    calendar: new DrizzleCalendarStore(env.db),
    finance: new DrizzleFinanceStore(env.db),
    db: env.db,
    familyId,
  };
}

/** How a turn gets at the knowledge base: every member's tools read it, once an editor allowed its
 *  documents to go to the AI at `aiHost` (`knowledgeNotAllowed`: there is one, but nobody did). Notes (a write tool) are
 *  written on the server when the family's files are there (or will be: the app knows them and has
 *  no folder linked), else into the folder by the app, so only into the family's linked on the device. */
function knowledgeAccess(env: AiEnv, familyId: string, userId: string, context: ChatContext, aiHost: string | null) {
  if (context.knowledgeFiles && moduleEnabled("knowledge")) rootOf(env.db, familyId); // its first note needs the top folder
  const there = knowledgeForUser(env.db, familyId, userId);
  const knowledge = there && documentsAllowed(env.db, familyId, aiHost);
  const knowledgeFolder =
    knowledge && context.knowledgeFolder && getFolder(env.db, familyId)?.id === context.knowledgeFolder
      ? context.knowledgeFolder
      : undefined;
  const knowledgeFiles = knowledge && !!context.knowledgeFiles;
  const filesOnServer = knowledge && (hasFiles(env.db, familyId) || (knowledgeFiles && !knowledgeFolder));
  return { knowledge, knowledgeNotAllowed: there && !knowledge, knowledgeFolder, knowledgeFiles, filesOnServer };
}

/** A chat turn of the family (in the worker): its model, the instructions for the context, and
 *  the tools. Viewers (and families that switched changes off) get only the tools that read
 *  (the knowledge base's among them). */
export async function prepareTurn(
  env: AiEnv,
  chat: ChatRow,
  family: FamilyRow,
  context: ChatContext,
  signal?: AbortSignal,
): Promise<Turn> {
  const role = getRole(env.db, family.id, chat.user_id);
  if (!role) throw new HttpError(403, "You aren't a member of this family any more");
  const row = await loadRow(env.store, family.id);
  if (!row.base_url || !row.model) throw new HttpError(400, "The AI assistant isn't set up yet");
  const p = await provider(row, env);
  const search = searchOf(row, env);
  const stores = storesOf(env, family.id);
  const writes = row.allow_writes && role === "editor";
  const aiHost = providerHost(p.baseUrl);
  const { knowledge, knowledgeNotAllowed, knowledgeFolder, knowledgeFiles, filesOnServer } = knowledgeAccess(env, family.id, chat.user_id, context, aiHost);
  const [types, categories, accounts, settings, window] = await Promise.all([
    stores.calendar.listTypes(family.id),
    stores.finance.listCategories(family.id),
    stores.finance.listAccounts(family.id),
    stores.finance.getFinanceSettings(family.id),
    row.context_window || contextWindow(p, env.modelNet),
  ]);
  const system = systemPrompt({
    family,
    types,
    categories,
    accounts,
    currency: settings?.currency ?? "EUR",
    benchmark: benchmarkOf(settings, categories),
    ...context,
    writes,
    readOnly: writes ? undefined : role === "editor" ? "settings" : "viewer",
    search: !!search,
    reminders: !!context.reminders,
    appleCalendar: !!context.appleCalendar,
    knowledge,
    knowledgeNotAllowed,
    knowledgeNotes: writes && !!knowledgeFolder && !filesOnServer,
    knowledgePages: !!knowledgeFolder || knowledgeFiles,
    filesOnServer,
    mealTags: mealTagNames(env.db, family.id, context.lang),
    home: homeAddressOf(env.db, family.id),
    people: familyNames(env.db, family.id),
    memories: memoriesForPrompt(env.db, family.id),
  });
  return {
    provider: p,
    system,
    ctx: {
      ...stores,
      lang: context.lang,
      net: env.net,
      search,
      signal,
      chatId: chat.id,
      userId: chat.user_id,
      today: context.today,
      lookups: env.lookups,
      reminders: context.reminders,
      appleCalendar: context.appleCalendar,
      aiHost,
      knowledge,
      knowledgeFolder,
      knowledgeFiles,
      filesOnServer,
      agent: !!context.agent,
      contextWindow: window || DEFAULT_WINDOW,
    },
    modelNet: env.modelNet,
    writes,
    search: !!search,
    window: window || DEFAULT_WINDOW,
  };
}

/** POST /ai/categorize {ids?, from?, to?, skip?, lang?, similarOnly?}: sorts uncategorized transactions (the
 *  given ones, or those in the range after the first `skip`, at most 200 per request) into
 *  categories: like similar earlier transactions where those agree (`matched`, no AI needed),
 *  the rest by the model, which may search the web for unknown payees. With the family's
 *  finance memories (standing instructions) every row goes to the model, which follows them
 *  first, then the usual category; the similar match fills in only what it leaves open. Without AI settings, or with
 *  `similarOnly` (nothing may go to the AI), only the first step runs (`ai`: false). Returns `inverse` (ops for /finance/transactions that undo
 *  it) and `remaining`, the uncategorized rows in the range it didn't look at yet. The app
 *  waits for it (a batch of 200 at most, the web search limited to a minute). */
async function categorize({ req, load, finance }: Ctx, env: AiEnv) {
  const { family } = await load("edit");
  const body = await readBody(req);
  const row = await loadRow(env.store, family.id);
  if (body.similarOnly !== undefined && typeof body.similarOnly !== "boolean") throw new HttpError(400, "similarOnly must be true or false");
  const ai = !!(row.base_url && row.model) && body.similarOnly !== true;

  let candidates: TransactionRow[];
  let remaining = 0;
  if (body.ids !== undefined) {
    const ids = body.ids;
    if (!Array.isArray(ids) || ids.length > MAX_CATEGORIZE || ids.some((id) => typeof id !== "string" || !UUID_RE.test(id))) {
      throw new HttpError(400, `ids must be at most ${MAX_CATEGORIZE} transaction ids`);
    }
    candidates = (await finance.getTransactions(family.id, ids as string[])).filter((t) => !t.category_id);
  } else {
    const from = body.from ?? undefined,
      to = body.to ?? undefined;
    for (const d of [from, to]) {
      if (d !== undefined && !isValidDate(d)) throw new HttpError(400, "from/to must be YYYY-MM-DD");
    }
    const skip = body.skip ?? 0;
    if (!Number.isInteger(skip) || (skip as number) < 0) throw new HttpError(400, "skip must be a whole number");
    const open = (await finance.listTransactions(family.id, from as string, to as string))
      .filter((t) => !t.category_id)
      .slice(skip as number);
    candidates = open.slice(0, MAX_CATEGORIZE);
    remaining = open.length - candidates.length;
  }

  const [categories, all] = await Promise.all([
    finance.listCategories(family.id),
    candidates.length ? finance.listTransactions(family.id) : [],
  ]);
  const sorted = all.filter((t) => t.category_id);
  const similar = matchSimilar(candidates, sorted, categories);
  // The family's standing instructions come first: with them every row goes to the model (with
  // its usual category), and the similar match only fills in what it leaves open.
  const instructions = ai ? listMemories(env.db, family.id, "finance").map((m) => m.text) : [];
  const rest = instructions.length ? candidates : candidates.filter((t) => !similar.has(t.id));
  const byAi =
    ai && rest.length && categories.length
      ? await suggestCategories({
          provider: await provider(row, env),
          net: env.modelNet,
          categories,
          rows: rest,
          sorted,
          lang: body.lang === "de" ? "de" : "en",
          search: searchOf(row, env),
          tools: storesOf(env, family.id),
          signal: req.signal,
          instructions,
          usual: similar,
        })
      : new Map<string, string>();
  const fallback = [...similar].filter(([id]) => !byAi.has(id));
  const assignments = [
    ...fallback.map(([id, categoryId]) => ({ id, categoryId, source: "similar" })),
    ...[...byAi].map(([id, categoryId]) => ({ id, categoryId, source: "ai" })),
  ];
  const ops = assignments.map(({ id, categoryId }) => ({ action: "update", id, categoryId }));
  const { inverse } = ops.length ? await applyTransactionOps(finance, family.id, ops) : { inverse: [] };
  return json({ changed: ops.length, matched: fallback.length, considered: candidates.length, remaining, ai, inverse, assignments });
}

/** POST /ai/letter {text, today?, lang?, tags?}: the events, tasks and deadlines in a letter's
 *  text (the app's letter scan), for the app to list, edit and add, and how to file it:
 *  `{ai, source?, items, filing}` with suggest_items' ops (tasks and deadlines to the default
 *  Reminders list) and `filing` {title?, date?, person?, tags} (tags only of `tags`). Without AI settings
 *  `ai` is false and there are no items. One completion in the request (letter.ts). */
async function letter({ req, load, db, now }: Ctx, env: AiEnv) {
  const { family } = await load("edit");
  const input = letterInput(await readBody(req), now);
  const model = await familyModel(env, family.id);
  if (!model) return json({ ai: false, items: [] }, 200, NO_STORE);
  const result = await readLetter(model.provider, input, familyNames(db, family.id), env.modelNet, req.signal);
  return json({ ai: true, ...result }, 200, NO_STORE);
}

/** GET /families/{id}/agent: instructions for AI agents that use the API with the user's
 *  token (Markdown), with the family's entry types and ready-to-use URLs. */
async function agent({ db, store, publicBase, loadWith }: Ctx): Promise<Response> {
  const [{ family, access }, types] = await loadWith("view", (id) => store.listTypes(id));
  const doc = buildAgentDoc({
    base: publicBase,
    readOnly: access !== "edit",
    family,
    types,
    members: familyNames(db, family.id).map(({ id, name }) => ({ id, name })),
    today: new Date().toISOString().slice(0, 10),
    refreshSeconds: 15,
  });
  return new Response(doc, {
    headers: { ...NO_STORE, "access-control-allow-origin": "*", "content-type": "text/markdown; charset=utf-8" },
  });
}

/** POST /families/{id}/agent/token: a one-hour API token for an outside AI agent that works only
 *  for this family's API (`auth_tokens.family_id`, lib/auth/token-scope.ts), and the prompt to
 *  paste into the agent. Any member; the agent acts with the user's role. An agent token can't
 *  mint another (403), or it could keep its access for ever. */
async function agentToken({ db, publicBase, load, requireUser, scopedTo, now }: Ctx): Promise<Response> {
  const user = requireUser();
  if (scopedTo) throw new HttpError(403, "An agent token can't create tokens.");
  const { family, access } = await load("view");
  const { token, row } = createToken(
    db,
    { userId: user.id, kind: "api", name: AGENT_TOKEN_NAME, ttlMs: AGENT_TOKEN_TTL_MS, familyId: family.id },
    now,
  );
  const expiresAt = row.expiresAt!;
  const prompt = buildAgentPrompt({
    base: publicBase,
    family: { id: family.id, name: family.name },
    readOnly: access !== "edit",
    today: now.toISOString().slice(0, 10),
    token,
    expiresAt,
    modules: enabledModules(),
  });
  return json({ token, expiresAt: expiresAt.toISOString(), prompt }, 201, NO_STORE);
}
