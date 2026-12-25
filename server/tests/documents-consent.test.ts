// The family's documents and its AI provider (lib/knowledge/consent.ts): until an editor agreed,
// naming the provider, nothing of the knowledge base is sent: no cards, no page scans, no tools or
// earlier results in a chat. Another provider is asked for again; withdrawing stops what waits.

import { createHash } from "node:crypto";
import { existsSync } from "node:fs";
import { join } from "node:path";
import { eq } from "drizzle-orm";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { createFamilyApi } from "@/lib/api/family-api";
import { handleAi } from "@/lib/assistant/routes";
import { runTool, type ToolContext, TOOLS } from "@/lib/assistant/tools";
import { createToken } from "@/lib/auth/tokens";
import { aiSettings, kbDocuments, kbPageScans, users } from "@/lib/db/schema";
import { KnowledgeCardRunner } from "@/lib/knowledge/card-runner";
import { DOCUMENTS_NOT_ALLOWED } from "@/lib/knowledge/consent";
import { handleKnowledge } from "@/lib/knowledge/routes";
import { KnowledgeRunner } from "@/lib/knowledge/runner";
import { KnowledgeScanRunner } from "@/lib/knowledge/scan-runner";
import { overrideSettings } from "@/lib/settings/current";
import { resetSettings } from "@/lib/settings/store";
import { AI, type AssistantTest, assistantTest, BASE, configure, fakeFetch, KEY } from "@/lib/test/assistant";
import { NOW } from "@/lib/test/factories";
import { mediaFolder } from "@/lib/test/files";

const HOST = "mock.test";
const JPEG = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3]);
const TEXT = "Hausratversicherung. Die Selbstbeteiligung beträgt 150 Euro je Schadensfall.";
const CONTEXT = { today: "2026-11-02", year: 2026, lang: "en", page: "overview" };
const sha = (s: string) => createHash("sha256").update(s).digest("hex");

type Res = { status: number; data: any }; // eslint-disable-line @typescript-eslint/no-explicit-any

let t: AssistantTest;
let media: ReturnType<typeof mediaFolder>;
/** Every request body the provider got. */
let sent: string[];
/** Runs before a request reaches the provider. */
let onRequest: (() => void) | null;
let call: (method: string, path: string, body?: unknown) => Promise<Res>;
const runners: { stop: (ms: number) => Promise<void> }[] = [];

function api(token: string) {
  const handler = createFamilyApi([handleKnowledge, handleAi(t.env)], { db: t.db, appUrl: "http://ohana.test", now: () => NOW });
  return async (method: string, path: string, body?: unknown): Promise<Res> => {
    const jpeg = Buffer.isBuffer(body);
    const res = await handler(
      new Request(`${BASE}/families/${t.familyId}${path}`, {
        method,
        headers: { authorization: `Bearer ${token}`, ...(body !== undefined ? { "content-type": jpeg ? "image/jpeg" : "application/json" } : {}) },
        body: body === undefined ? undefined : jpeg ? new Uint8Array(body) : JSON.stringify(body),
      }),
    );
    const text = await res.text();
    return { status: res.status, data: text.startsWith("{") ? JSON.parse(text) : text };
  };
}

beforeEach(async () => {
  media = mediaFolder();
  sent = [];
  onRequest = null;
  const fetch = ((input: string | URL | Request, init?: RequestInit) => {
    if (typeof init?.body === "string") sent.push(init.body);
    onRequest?.();
    // Another provider answers like the mock.
    const url = String(input instanceof Request ? input.url : input).replace("https://other.test/v1", AI);
    return fakeFetch(url, init);
  }) as typeof globalThis.fetch;
  t = assistantTest({ env: { modelNet: { fetch, resolve: () => Promise.resolve(["93.184.216.34"]) } } });
  t.db.update(users).set({ name: "Anna" }).where(eq(users.id, t.editor.id)).run();
  call = api(t.editor.token);
  await configure(t);
});

afterEach(async () => {
  resetSettings();
  await Promise.all(runners.splice(0).map((r) => r.stop(1000)));
  await t.stop();
  media.clean();
});

async function upload(path = "Police.pdf", extra: Record<string, unknown> = {}) {
  const folderId = (await call("POST", "/knowledge/folder")).data.folder.id;
  const res = await call("PUT", "/knowledge/documents", { folderId, path, size: 1, mtime: 1_700_000_000_000, hash: sha(path), tags: [], reader: 2, pages: [TEXT], ...extra });
  expect(res.status).toBe(202);
  return res.data.id as string;
}
const manifest = async () =>
  call("POST", "/knowledge/manifest", {
    folderId: (await call("POST", "/knowledge/folder")).data.folder.id,
    files: [{ path: "Police.pdf", size: 1, mtime: 1_700_000_000_000, hash: sha("Police.pdf"), tags: [], reader: 2 }],
  });
const scan = (id: string, page = 1, force = "") => call("PUT", `/knowledge/documents/${id}/pages/${page}/scan?hash=${doc(id).hash}${force}`, JPEG);
const allow = (allowed = true, host = HOST) => call("PUT", "/ai/documents", { allowed, host });
const doc = (id: string) => t.db.select().from(kbDocuments).where(eq(kbDocuments.id, id)).get()!;
const scanRows = () => t.db.select().from(kbPageScans).all();

async function run(r: { tick(): number; idle(ms: number): Promise<void>; stop(ms: number): Promise<void> }) {
  runners.push(r);
  const started = r.tick();
  await r.idle(5000);
  return started;
}
const index = () => run(new KnowledgeRunner(t.db, { now: () => NOW, log: () => {} }));
const cards = () => run(new KnowledgeCardRunner(t.env, { now: () => NOW, log: () => {} }));
const scans = () => run(new KnowledgeScanRunner(t.env, { now: () => NOW, log: () => {} }));

// eslint-disable-next-line @typescript-eslint/no-explicit-any
async function idle(id: string): Promise<any[]> {
  for (let i = 0; i < 500; i++) {
    const res = await t.call("GET", `${t.ai}/chats/${id}`);
    if (res.data.chat.status === "idle" && !res.data.chat.queue?.length) return res.data.items;
    await new Promise((r) => setTimeout(r, 10));
  }
  throw new Error("The chat kept running");
}
async function chat(text: string, extra: object = {}) {
  const res = await t.call("POST", `${t.ai}/chats`, { text, ...CONTEXT, ...extra });
  expect(res.status, JSON.stringify(res.data)).toBe(200);
  const id = res.data[0].data.id as string;
  await idle(id);
  return id;
}
async function say(id: string, text: string) {
  expect((await t.call("POST", `${t.ai}/chats/${id}/messages`, { text, ...CONTEXT })).status).toBe(200);
  return idle(id);
}
const toolsOf = (body: string) => ((JSON.parse(body).tools ?? []) as { function: { name: string } }[]).map((x) => x.function.name);
const systemOf = (body: string) => JSON.parse(body).messages[0].content as string;
const KNOWLEDGE = /knowledge/;

describe("without an editor's consent", () => {
  it("nothing is sent: cards wait, page scans are refused and not asked for", async () => {
    const id = await upload();
    await index();
    expect(await cards()).toBe(0);
    expect(doc(id)).toMatchObject({ status: "ready", cardStatus: "pending", cardAttempts: 0 });
    expect(await scan(id)).toEqual({ status: 409, data: { error: DOCUMENTS_NOT_ALLOWED } });
    expect((await scan(id, 1, "&force=1")).status).toBe(409);
    expect((await manifest()).data).toEqual({ upload: [] });
    expect((await call("POST", "/knowledge/cards", { all: true })).data).toEqual({ error: DOCUMENTS_NOT_ALLOWED });
    // A scan that is there all the same isn't read.
    const path = `knowledge/${t.familyId}/x.jpg`;
    t.db.insert(kbPageScans).values({ documentId: id, familyId: t.familyId, page: 1, hash: doc(id).hash, path, forced: true, createdAt: NOW, updatedAt: NOW }).run();
    expect(await scans()).toBe(0);
    expect(sent).toEqual([]);
    expect((await call("GET", "/knowledge/status")).data).toMatchObject({
      cards: false,
      scans: false,
      aiScans: true,
      working: 0,
      aiConsent: { needed: true, allowed: false, host: HOST },
    });
  });

  it("an older app's switch for the folder is none", async () => {
    await upload();
    expect((await call("PATCH", "/knowledge/folder", { aiScans: true })).status).toBe(200);
    await index();
    expect(await cards()).toBe(0);
    expect((await call("GET", "/knowledge/status")).data.aiConsent).toEqual({ needed: true, allowed: false, host: HOST });
    expect((await call("GET", "/ai/settings")).data.documents).toEqual({ allowed: false, at: null, by: null });
  });

  it("the assistant has no knowledge tools, and says who can allow it", async () => {
    await upload();
    await index();
    await chat("knowledge selbstbeteiligung", { knowledgeFiles: true });
    expect(sent.length).toBeGreaterThan(0);
    for (const body of sent) {
      expect(toolsOf(body).filter((n) => KNOWLEDGE.test(n))).toEqual([]);
      expect(systemOf(body)).toContain("an editor can allow it in the app under Settings > Knowledge");
      expect(systemOf(body)).not.toContain("search_knowledge");
      expect(body).not.toContain("150 Euro");
    }
  });

  it("no tool runs, whatever the turn was set up with", async () => {
    await upload();
    const ctx = { db: t.db, familyId: t.familyId, userId: t.editor.id, lang: "en", knowledge: true, filesOnServer: true, knowledgeFiles: true, knowledgeFolder: "x" } as unknown as ToolContext;
    const names = Object.keys(TOOLS).filter((n) => KNOWLEDGE.test(n));
    expect(names).toHaveLength(8);
    for (const name of names) {
      const res = await runTool(name, JSON.stringify({ query: "a", documentId: "a", ops: [{}] }), ctx, new Set(names));
      expect([name, res.ok, res.result]).toEqual([name, false, { error: DOCUMENTS_NOT_ALLOWED }]);
    }
  });

  it("isn't needed without an AI or with the assistant off", async () => {
    overrideSettings({ modules: { disabled: ["assistant"] } });
    expect((await call("GET", "/knowledge/status")).data.aiConsent.needed).toBe(false);
    resetSettings();
    await configure(t, { baseUrl: "" });
    expect((await call("GET", "/knowledge/status")).data.aiConsent).toEqual({ needed: false, allowed: false, host: null });
    expect((await call("GET", "/ai/settings")).data.providerHost).toBeNull();
    expect((await allow()).status).toBe(409);
  });
});

describe("the consent", () => {
  it("is an editor's, for the provider they were shown", async () => {
    const viewer = api(t.viewer.token);
    const agent = api(createToken(t.db, { userId: t.editor.id, kind: "api", ttlMs: null, familyId: t.familyId }, NOW).token);
    expect((await viewer("PUT", "/ai/documents", { allowed: true, host: HOST })).status).toBe(403);
    expect((await agent("PUT", "/ai/documents", { allowed: true, host: HOST })).status).toBe(403);
    expect((await allow(true, "other.test")).status).toBe(409);
    for (const body of [{}, { allowed: "yes", host: HOST }, { allowed: true }, { allowed: true, host: 1 }, { allowed: true, host: " " }]) {
      expect((await call("PUT", "/ai/documents", body)).status).toBe(400);
    }
    expect((await call("GET", "/ai/settings")).data).toMatchObject({ providerHost: HOST, documents: { allowed: false } });

    const res = await allow();
    expect(res.status).toBe(200);
    const documents = { allowed: true, at: NOW.toISOString(), by: "Anna" };
    expect(res.data).toMatchObject({ configured: true, canEdit: true, providerHost: HOST, documents });
    expect((await viewer("GET", "/ai/settings")).data).toMatchObject({ canEdit: false, providerHost: HOST, documents });
    expect((await call("GET", "/knowledge/status")).data).toMatchObject({ scans: true, aiConsent: { needed: false, allowed: true, host: HOST } });
    // Saving other settings leaves it.
    expect((await call("PUT", "/ai/settings", { model: "mock-small" })).data.documents).toEqual(documents);
  });

  it("lets what waited go on: the cards are written, the unchecked files asked for", async () => {
    // A device that doesn't know yet says it sends the pages.
    const id = await upload("Police.pdf", { scansChecked: true });
    await index();
    expect(await cards()).toBe(0);
    await allow();
    expect(await cards()).toBe(1);
    expect(doc(id).cardStatus).toBe("ready");
    expect((await manifest()).data).toEqual({ upload: ["Police.pdf"] });
    expect((await scan(id)).status).toBe(202);
    expect(await scans()).toBe(1);
    expect(doc(id).aiPages).toBe("[1]");
  });

  it("doesn't count for another provider, whose own is asked for", async () => {
    await allow();
    const id = await upload("Police.pdf", { scansChecked: true });
    await index();
    expect((await scan(id)).status).toBe(202);
    const [{ path }] = scanRows();
    const other = await call("PUT", "/ai/settings", { baseUrl: "https://other.test/v1", apiKey: KEY });
    expect(other.data).toMatchObject({ providerHost: "other.test", documents: { allowed: false, at: null, by: null } });
    expect((await call("GET", "/knowledge/status")).data.aiConsent).toEqual({ needed: true, allowed: false, host: "other.test" });
    // The picture meant for the first one is gone.
    expect(scanRows()).toEqual([]);
    expect(existsSync(join(media.dir, path))).toBe(false);
    expect([await cards(), await scans()]).toEqual([0, 0]);
    expect(sent).toEqual([]);
    expect((await allow()).status).toBe(409);
    expect((await allow(true, "other.test")).status).toBe(200);
    expect(await cards()).toBe(1);
    expect((await manifest()).data).toEqual({ upload: ["Police.pdf"] });
  });

  it("stays the family's when the editor who gave it is gone", async () => {
    await allow();
    t.db.update(aiSettings).set({ documentsConsentById: null }).run();
    expect((await call("GET", "/ai/settings")).data.documents).toEqual({ allowed: true, at: NOW.toISOString(), by: null });
  });
});

describe("withdrawing it", () => {
  it("deletes the open scans and their pictures, keeps the summaries, and stops the rest", async () => {
    await allow();
    const id = await upload("Police.pdf", { scansChecked: true });
    await index();
    await cards();
    const { summary } = doc(id);
    expect(summary).toBeTruthy();
    await scan(id);
    const [{ path }] = scanRows();
    expect(existsSync(join(media.dir, path))).toBe(true);

    const res = await call("PUT", "/ai/documents", { allowed: false });
    expect(res.data.documents).toEqual({ allowed: false, at: null, by: null });
    expect(scanRows()).toEqual([]);
    expect(existsSync(join(media.dir, path))).toBe(false);
    expect(doc(id)).toMatchObject({ summary, cardStatus: "ready", scansChecked: false });
    await call("POST", `/knowledge/documents/${id}/card`);
    sent.length = 0;
    expect([await cards(), await scans()]).toEqual([0, 0]);
    expect((await scan(id)).status).toBe(409);
    expect(sent).toEqual([]);
    // Allowed again: the device is asked for the pages it had sent.
    await allow();
    expect((await manifest()).data).toEqual({ upload: ["Police.pdf"] });
  });

  it("while a card or scan is about to be sent: it isn't", async () => {
    await allow();
    const id = await upload();
    await index();
    // The runners read the settings right before the request: withdrawn just then.
    const read = t.store.getAiSettings.bind(t.store);
    t.store.getAiSettings = async (familyId) => {
      const row = await read(familyId);
      t.db.update(aiSettings).set({ documentsConsentHost: null }).run();
      return row;
    };
    expect(await cards()).toBe(1);
    expect(doc(id)).toMatchObject({ cardStatus: "pending", cardRunToken: null, cardAttempts: 0 });
    t.store.getAiSettings = read;
    await allow();
    await scan(id);
    t.store.getAiSettings = async (familyId) => {
      const row = await read(familyId);
      t.db.update(aiSettings).set({ documentsConsentHost: "other.test" }).run();
      return row;
    };
    expect(await scans()).toBe(1);
    expect(scanRows()).toMatchObject([{ status: "waiting", runToken: null, attempts: 0 }]);
    expect(sent).toEqual([]);
  });

  it("while the provider works on a card or scan: the answer is dropped", async () => {
    await allow();
    const id = await upload();
    await index();
    let withdrawn: Promise<Res> | null = null;
    onRequest = () => (withdrawn ??= allow(false));
    expect(await cards()).toBe(1);
    expect((await withdrawn!).status).toBe(200);
    expect(doc(id)).toMatchObject({ cardStatus: "pending", summary: null, cardRunToken: null });
    onRequest = null;
    await allow();
    await scan(id);
    withdrawn = null;
    onRequest = () => (withdrawn ??= allow(false));
    expect(await scans()).toBe(1);
    await withdrawn!;
    expect(doc(id)).toMatchObject({ text: JSON.stringify([TEXT]), aiPages: "[]" });
    expect(scanRows()).toEqual([]);
  });

  it("leaves what a chat read before out of its next requests; the chat keeps it", async () => {
    await allow();
    await upload();
    await index();
    const id = await chat("knowledge selbstbeteiligung");
    expect(sent.at(-1)).toContain("150 Euro");
    const messages = async () => JSON.stringify((await t.store.listChatMessages(id)).map((r) => r.message));
    const before = await messages();
    expect(before).toContain("150 Euro");

    await allow(false);
    sent.length = 0;
    await say(id, "hello again");
    expect(sent.length).toBeGreaterThan(0);
    for (const body of sent) {
      expect(body).not.toContain("150 Euro");
      expect(body).not.toContain("Police.pdf");
      expect(body).not.toContain("[[k:");
      expect(body).toContain("knowledge selbstbeteiligung"); // what the user wrote stays
    }
    expect((await messages()).startsWith(before.slice(0, -1))).toBe(true);
    // Allowed again, it is there again.
    await allow();
    await say(id, "and now");
    expect(sent.at(-1)).toContain("150 Euro");
  });

  it("leaves out the summary of a long chat that read documents", async () => {
    await allow();
    await upload();
    await index();
    const id = await chat("knowledge selbstbeteiligung");
    const seq = (await t.store.listChatMessages(id)).length;
    await t.store.addChatMessages(id, [{ seq, message: { role: "summary", content: "The deductible is 150 Euro.", from: seq } }]);
    await say(id, "hello");
    expect(sent.at(-1)).toContain("The deductible is 150 Euro.");
    await allow(false);
    await say(id, "hello again");
    expect(sent.at(-1)).not.toContain("150 Euro");
    expect(sent.at(-1)).toContain("hello again");
  });

  it("while a turn runs: what its tools read already isn't sent, and they read nothing more", async () => {
    await allow();
    await upload();
    await index();
    let n = 0;
    onRequest = () => {
      // Withdrawn while the model decides to search.
      if (++n === 1) t.db.update(aiSettings).set({ documentsConsentHost: null }).run();
    };
    const id = await chat("knowledge selbstbeteiligung");
    expect(sent.length).toBeGreaterThan(1);
    expect(sent.join()).not.toContain("150 Euro");
    expect((await idle(id)).find((it) => it.kind === "tool")).toMatchObject({ name: "search_knowledge", status: "error" });
  });

  it("while pages are asked for: they aren't taken", async () => {
    await allow();
    const doc = await upload();
    await index();
    const folder = (await call("GET", "/knowledge/folder")).data.folder.id;
    const id = await chat(`look at ${doc} pages 1`, { knowledgeFolder: folder });
    const pages = (await idle(id)).at(-1);
    expect(pages).toMatchObject({ kind: "pages", pages: [1] });
    await allow(false);
    expect(await call("PUT", `/ai/chats/${id}/pages?call=${pages.id}&page=1`, JPEG)).toEqual({ status: 409, data: { error: DOCUMENTS_NOT_ALLOWED } });
    sent.length = 0;
    expect((await t.call("POST", `${t.ai}/chats/${id}/pages`, { id: pages.id, sent: [1], ...CONTEXT })).status).toBe(200);
    const items = await idle(id);
    expect(items.find((it) => it.kind === "pages").answer).toEqual({ error: DOCUMENTS_NOT_ALLOWED });
    expect(sent.join()).not.toContain("image_url");
  });
});
