// The assistant's pictures (lib/assistant/tools/photos.ts, chat-photos.ts): getting one from the web
// (never from private addresses, only real pictures) into the chat's folder, setting it or an
// attached one as a recipe's, the family's or a member's photo, and undoing that through the
// family API, which puts the files before back. Who may: editors, agent tokens no members.

import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { eq } from "drizzle-orm";
import sharp from "sharp";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { MAX_CHAT_IMAGES } from "@/lib/assistant/chat-photos";
import { pageImages } from "@/lib/assistant/net";
import { pruneChatFiles } from "@/lib/assistant/page-images";
import { runTool, type ToolContext, TOOLS, toolsFor } from "@/lib/assistant/tools";
import { createToken } from "@/lib/auth/tokens";
import { families, familyMembers, familyPeople, recipes } from "@/lib/db/schema";
import { addPerson } from "@/lib/families/people";
import { cropMemberPhoto, setMemberPhoto } from "@/lib/families/photos";
import { type AssistantTest, assistantTest, configure, type Event, fakeFetch, toolContext } from "@/lib/test/assistant";
import { NOW } from "@/lib/test/factories";

const picture = (background: string, width = 800, height = 600) =>
  sharp({ create: { width, height, channels: 3, background } });
const SVG = '<svg xmlns="http://www.w3.org/2000/svg" width="300" height="300"><rect width="300" height="300"/></svg>';
const PAGE = `<html><head><title>Soup</title><meta property="og:image" content="/soup.png"></head><body><p>Good.</p>
  <img src="/pixel.gif" width="1" height="1"><img src="data:image/png;base64,AA"><img src="/logo.svg">
  <img data-src="bowl.jpg" src="data:image/gif;base64,AA" alt="A bowl &amp; spoon"><img src="/soup.png"></body></html>`;

let dir: string;
let t: AssistantTest;
let requests: string[];
/** The tools' clock: every call a second later, as photo files are named by the time. */
let clock: number;

const web = (async (input: string | URL | Request, init?: RequestInit) => {
  const url = new URL(input instanceof Request ? input.url : String(input));
  if (url.hostname !== "img.test") return fakeFetch(input, init);
  requests.push(url.href);
  const answer = (body: Buffer | string, type: string) =>
    new Response(typeof body === "string" ? body : new Uint8Array(body), { headers: { "content-type": type } });
  switch (url.pathname) {
    case "/soup.png":
      return answer(await picture("red").png().toBuffer(), "image/png");
    case "/huge.jpg":
      return answer(await picture("blue", 3000, 1000).jpeg().toBuffer(), "application/octet-stream");
    case "/page":
      return answer(PAGE, "text/html; charset=utf-8");
    case "/bare":
      return answer("<html><body>Nothing here</body></html>", "text/html");
    case "/logo.svg":
      return answer(SVG, "image/svg+xml");
    case "/disguised.png":
      return answer(SVG, "image/png");
    case "/broken.png":
      return answer("not a picture", "image/png");
    case "/heavy.png":
      return new Response("x", { headers: { "content-type": "image/png", "content-length": "20000000" } });
    case "/private":
      return new Response(null, { status: 302, headers: { location: "http://192.168.1.1/cam.jpg" } });
  }
  return new Response("gone", { status: 404 });
}) as typeof fetch;

beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "ohana-assistant-photos-"));
  process.env.MEDIA_ROOT = dir;
  requests = [];
  clock = NOW.getTime();
  const net = { fetch: web, resolve: () => Promise.resolve(["93.184.216.34"]) };
  t = assistantTest({ env: { net } });
  t.db.insert(recipes).values({ id: "r1", familyId: t.familyId, title: "Tomato soup", listType: "KNOWN", createdAt: NOW, updatedAt: NOW }).run();
});
afterEach(async () => {
  await t.stop();
  delete process.env.MEDIA_ROOT;
  rmSync(dir, { recursive: true, force: true });
});

/** The conversation's chat id, for the tools called directly. */
async function chat(attachments: { kind: string; name: string; url: string }[] = []): Promise<string> {
  await configure(t);
  const res = await t.call("POST", `${t.ai}/chats`, { text: "Hello", attachments, today: "2026-11-02", lang: "en" });
  return (res.data as Event[]).find((e) => e.event === "chat")!.data.id;
}

const ctxOf = (chatId: string, more: Partial<ToolContext> = {}): ToolContext => ({
  ...toolContext(t, "2026-11-02"),
  chatId,
  net: t.env.net,
  now: () => new Date((clock += 1000)),
  ...more,
});
const run = async (name: string, args: unknown, ctx: ToolContext) =>
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  (await runTool(name, JSON.stringify(args), ctx, new Set(Object.keys(TOOLS)))) as any;
const download = async (ctx: ToolContext, path = "/soup.png") =>
  (await run("download_image", { url: `https://img.test${path}` }, ctx)).result.image as string;
const undo = (res: { change: { undo: { method: string; path: string; body: unknown }[] } }, call = t.call) => {
  const [step] = res.change.undo;
  return call(step.method, t.f + step.path, step.body);
};

const recipeImage = () => t.db.select().from(recipes).where(eq(recipes.id, "r1")).get()!.image;
const memberRow = () => t.db.select().from(familyMembers).where(eq(familyMembers.userId, t.editor.id)).get()!;
const color = async (rel: string) => {
  const { channels } = await sharp(join(dir, rel)).stats();
  const [r, g, b] = channels.map((c) => c.mean > 128);
  return r && !g && !b ? "red" : b && !r && !g ? "blue" : g && !r && !b ? "lime" : "other";
};

describe("download_image", () => {
  it("keeps a picture with the chat, at most 2048 px, and a page's main one", async () => {
    const id = await chat();
    const ctx = ctxOf(id);
    const soup = await run("download_image", { url: "https://img.test/soup.png" }, ctx);
    expect(soup).toMatchObject({ ok: true, result: { width: 800, height: 600, source: "https://img.test/soup.png" } });
    expect(soup.change).toBeUndefined();
    expect(existsSync(join(dir, "assistant", t.familyId, id, `image_${soup.result.image}.webp`))).toBe(true);
    expect((await run("download_image", { url: "https://img.test/huge.jpg" }, ctx)).result).toMatchObject({ width: 2048, height: 683 });
    const page = await run("download_image", { url: "https://img.test/page" }, ctx);
    expect(page.result).toMatchObject({ width: 800, source: "https://img.test/soup.png" });
  });

  it("refuses private addresses, what is no picture, and too much", async () => {
    const id = await chat();
    const ctx = ctxOf(id, { net: { ...t.env.net, allowPrivate: true } });
    const error = async (url: string) => {
      const res = await run("download_image", { url }, ctx);
      expect(res.ok).toBe(false);
      return res.result.error as string;
    };
    expect(await error("http://127.0.0.1/a.png")).toMatch(/Private addresses/);
    expect(await error("https://img.test/private")).toMatch(/Private addresses/);
    expect(await error("file:///etc/passwd")).toMatch(/http/);
    expect(await error("https://img.test/logo.svg")).toMatch(/no picture/);
    expect(await error("https://img.test/disguised.png")).toMatch(/no picture/);
    expect(await error("https://img.test/broken.png")).toMatch(/no picture/);
    expect(await error("https://img.test/heavy.png")).toMatch(/too large/);
    expect(await error("https://img.test/none")).toMatch(/404/);
    expect(await error("https://img.test/bare")).toMatch(/no main picture/);
    expect(existsSync(join(dir, "assistant", t.familyId, id))).toBe(false);
  });

  it("stops at the chat's limit", async () => {
    const ctx = ctxOf(await chat());
    for (let i = 0; i < MAX_CHAT_IMAGES; i++) await download(ctx);
    expect((await run("download_image", { url: "https://img.test/soup.png" }, ctx)).result.error).toMatch(/pictures already/);
  });

  it("finds a page's pictures: the main one first, no icons, pixels or data", async () => {
    expect(pageImages(PAGE, "https://img.test/page")).toEqual([
      { url: "https://img.test/soup.png" },
      { url: "https://img.test/bowl.jpg", alt: "A bowl & spoon" },
    ]);
    const res = await run("fetch_page", { url: "https://img.test/page" }, ctxOf("c"));
    expect(res.result.images).toHaveLength(2);
    expect(res.result.text).toBe("Good.");
  });
});

describe("set_photo", () => {
  it("sets a recipe's photo; undoing puts the one before, then none, back", async () => {
    const ctx = ctxOf(await chat());
    const first = await run("set_photo", { of: "recipe", recipe: "tomato soup", image: await download(ctx) }, ctx);
    expect(first).toMatchObject({ ok: true, change: { kind: "recipes", summary: "Set the photo of the recipe “Tomato soup”" } });
    const red = recipeImage();
    expect(await color(red)).toBe("red");
    const bytes = readFileSync(join(dir, red));
    const second = await run("set_photo", { of: "recipe", recipe: "r1", image: await download(ctx, "/huge.jpg") }, ctx);
    const blue = recipeImage();
    expect(await color(blue)).toBe("blue");
    expect(existsSync(join(dir, red))).toBe(false);

    // Only the newest change can go first.
    expect((await undo(first)).status).toBe(409);
    expect((await undo(second)).status).toBe(200);
    expect(recipeImage()).toBe(red);
    expect(readFileSync(join(dir, red)).equals(bytes)).toBe(true);
    expect(existsSync(join(dir, blue))).toBe(false);
    expect((await undo(second)).status).toBe(404);
    expect((await undo(first)).status).toBe(200);
    expect(recipeImage()).toBe("");
    expect(readdirSync(join(dir, "recipes"))).toEqual([]);
  });

  it("sets a member's photo; undoing brings back square, original and crop", async () => {
    const actor = { id: t.editor.id };
    await setMemberPhoto(t.db, actor, t.familyId, t.editor.id, await picture("lime").png().toBuffer(), NOW);
    await cropMemberPhoto(t.db, actor, t.familyId, t.editor.id, { x: 0, y: 0, w: 0.3, h: 0.4 }, new Date(NOW.getTime() + 500));
    const { photo, photoOriginal, photoCrop } = memberRow();
    const ctx = ctxOf(await chat());
    const res = await run("set_photo", { of: "member", member: t.editor.id, image: await download(ctx) }, ctx);
    expect(res).toMatchObject({ ok: true, change: { kind: "family" } });
    expect(await color(memberRow().photo!)).toBe("red");
    expect(memberRow().photoCrop).toBeNull();
    expect((await sharp(join(dir, memberRow().photo!)).metadata()).width).toBe(512);
    expect((await undo(res)).status).toBe(200);
    expect(memberRow()).toMatchObject({ photo, photoOriginal, photoCrop });
    expect(await color(photoOriginal!)).toBe("lime");
    expect(readdirSync(join(dir, "members", t.familyId))).toHaveLength(2);
  });

  it("sets the family's photo and that of someone without an account", async () => {
    const { person } = addPerson(t.db, { id: t.editor.id }, t.familyId, { name: "Mia" }, NOW);
    const ctx = ctxOf(await chat());
    const image = await download(ctx);
    const family = await run("set_photo", { of: "family", image }, ctx);
    const mia = await run("set_photo", { of: "member", member: "mia", image }, { ...ctx, lang: "de" });
    expect(mia.change.summary).toBe("Foto von Mia festgelegt");
    const rows = () => [
      t.db.select().from(families).where(eq(families.id, t.familyId)).get()!.photo,
      t.db.select().from(familyPeople).where(eq(familyPeople.id, person.id)).get()!.photo,
    ];
    for (const rel of rows()) expect(await color(rel!)).toBe("red");
    expect((await undo(family)).status).toBe(200);
    expect((await undo(mia)).status).toBe(200);
    expect(rows()).toEqual([null, null]);
  });

  it("takes pictures the user attached, from the newest message that has some", async () => {
    const url = async (background: string) =>
      `data:image/png;base64,${(await picture(background, 200, 200).png().toBuffer()).toString("base64")}`;
    const id = await chat([
      { kind: "image", name: "a.png", url: await url("lime") },
      { kind: "image", name: "b.png", url: await url("blue") },
    ]);
    const ctx = ctxOf(id);
    const set = (image: string) => run("set_photo", { of: "recipe", recipe: "r1", image }, ctx);
    expect((await set("attached")).ok).toBe(true);
    expect(await color(recipeImage())).toBe("lime");
    expect((await set("attached:2")).ok).toBe(true);
    expect(await color(recipeImage())).toBe("blue");
    expect((await set("attached:3")).result.error).toMatch(/2 attached pictures/);
  });

  it("says what is wrong, and changes nothing", async () => {
    const ctx = ctxOf(await chat());
    const image = await download(ctx);
    const error = async (args: unknown, c = ctx) => (await run("set_photo", args, c)).result.error as string;
    expect(await error({ of: "recipe", recipe: "r1", image: "attached" })).toMatch(/attached no picture/);
    expect(await error({ of: "recipe", recipe: "r1", image: "../../x" })).toMatch(/No such picture/);
    expect(await error({ of: "recipe", recipe: "Lasagne", image })).toMatch(/No recipe/);
    expect(await error({ of: "member", member: "Bob", image })).toMatch(/isn't one of/);
    expect(await error({ of: "dog", image })).toMatch(/of must be/);
    // A picture belongs to its chat.
    expect(await error({ of: "recipe", recipe: "r1", image }, { ...ctx, chatId: "other" })).toMatch(/No such picture/);
    expect(recipeImage()).toBe("");
  });

  it("is for editors; an agent token sets and undoes no member's photo", async () => {
    const offered = (writes: boolean) => toolsFor({ writes, search: false }).map((x) => x.function.name);
    expect(offered(true)).toEqual(expect.arrayContaining(["download_image", "set_photo"]));
    expect(offered(false)).not.toContain("set_photo");
    expect(offered(false)).not.toContain("download_image");

    const ctx = ctxOf(await chat());
    const image = await download(ctx);
    const viewer = { ...ctx, userId: t.viewer.id };
    expect((await run("set_photo", { of: "recipe", recipe: "r1", image }, viewer)).ok).toBe(false);
    expect((await run("set_photo", { of: "family", image }, viewer)).ok).toBe(false);
    const member = { of: "member", member: t.editor.id, image };
    expect((await run("set_photo", member, { ...ctx, agent: true })).ok).toBe(false);

    const res = await run("set_photo", member, ctx);
    const recipe = await run("set_photo", { of: "recipe", recipe: "r1", image }, ctx);
    const agent = t.as(createToken(t.db, { userId: t.editor.id, kind: "api", familyId: t.familyId }, new Date()).token);
    expect((await undo(res, t.view)).status).toBe(403);
    expect((await undo(res, agent)).status).toBe(403);
    expect(memberRow().photo).not.toBeNull();
    expect((await undo(recipe, agent)).status).toBe(200);
  });

  it("keeps the photo before for 30 days", async () => {
    const ctx = ctxOf(await chat());
    const res = await run("set_photo", { of: "recipe", recipe: "r1", image: await download(ctx) }, ctx);
    const folder = join(dir, "assistant", t.familyId, ctx.chatId!);
    const days = (n: number) => new Date(Date.now() + n * 24 * 60 * 60 * 1000);
    pruneChatFiles(t.db, days(29));
    expect(readdirSync(folder)).toHaveLength(2);
    pruneChatFiles(t.db, days(31));
    expect(readdirSync(folder)).toEqual([]);
    expect((await undo(res)).status).toBe(404);
    expect(await color(recipeImage())).toBe("red");
  });

  it("leaves a photo set since alone", async () => {
    const ctx = ctxOf(await chat());
    const res = await run("set_photo", { of: "member", member: t.editor.id, image: await download(ctx) }, ctx);
    await setMemberPhoto(t.db, { id: t.editor.id }, t.familyId, t.editor.id, await picture("lime").png().toBuffer(), new Date(clock + 5000));
    expect((await undo(res)).status).toBe(409);
    expect(await color(memberRow().photo!)).toBe("lime");
  });
});

it("downloads and sets a photo in a chat; the files go with the chat", async () => {
  await configure(t);
  const context = { today: "2026-11-02", lang: "en" };
  const started = await t.call("POST", `${t.ai}/chats`, { text: "download https://img.test/page", ...context });
  const id = (started.data as Event[]).find((e) => e.event === "chat")!.data.id as string;
  const items = async () => (await t.call("GET", `${t.ai}/chats/${id}`)).data.items as { kind: string; [k: string]: unknown }[];
  const tool = (await items()).find((i) => i.kind === "tool")!;
  expect(tool).toMatchObject({ name: "download_image", status: "ok", summary: "img.test, 800 × 600" });
  const { image } = JSON.parse(tool.result as string);
  await t.call("POST", `${t.ai}/chats/${id}/messages`, { text: `use ${image} for the recipe Tomato soup`, ...context });
  const change = (await items()).find((i) => i.kind === "change")!;
  expect(change).toMatchObject({ change: "recipes", undo: [{ method: "POST", path: `/ai/chats/${id}/photo` }] });
  expect(await color(recipeImage())).toBe("red");
  expect((await t.call("DELETE", `${t.ai}/chats/${id}`)).status).toBe(200);
  expect(existsSync(join(dir, "assistant", t.familyId, id))).toBe(false);
  expect(await color(recipeImage())).toBe("red");
});
