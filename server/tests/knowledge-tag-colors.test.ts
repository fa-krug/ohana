// The colors of the family's tags (POST /knowledge/tags/color, lib/knowledge/tag-colors.ts): who may,
// the list and the files' items showing them, the devices told, renames and removals taking them
// along, and the colors Finder gives tags (PATCH / upload `tagColors`) taken only where the family
// has none.

import { afterEach, beforeEach, describe, expect, it } from "vitest";
import type { Db } from "@/lib/db";
import { createFamilyApi } from "@/lib/api/family-api";
import { handleDisabledModules } from "@/lib/api/disabled-modules";
import { createToken } from "@/lib/auth/tokens";
import { handleKnowledge } from "@/lib/knowledge/routes";
import { createTestDb } from "@/lib/test/db";
import { NOW, makeFamily, makeUser } from "@/lib/test/factories";
import { filesCaller, mediaFolder, sha } from "@/lib/test/files";
import { resetSettings } from "@/lib/settings/store";

const F = "/knowledge/files";

let db: Db;
let media: ReturnType<typeof mediaFolder>;
let editorId: string;
let familyId: string;
let edit: ReturnType<typeof filesCaller>;
let view: ReturnType<typeof filesCaller>;

beforeEach(() => {
  db = createTestDb();
  media = mediaFolder();
  editorId = makeUser(db, { name: "Anna" }).id;
  const viewerId = makeUser(db, { name: "Ben" }).id;
  familyId = makeFamily(db, editorId, [{ userId: viewerId, role: "viewer" }]).id;
  edit = filesCaller(db, familyId, editorId);
  view = filesCaller(db, familyId, viewerId);
});

afterEach(() => {
  media.clean();
  resetSettings();
});

const query = (params: Record<string, string>) => new URLSearchParams(params).toString();

async function upload(name: string, tags: string[] = [], extra: Record<string, string> = {}) {
  const res = await edit("PUT", `${F}/upload?${query({ name, hash: sha(name), tags: JSON.stringify(tags), ...extra })}`, name);
  expect(res.status).toBe(201);
  return res.data.item;
}

const item = async (id: string) => (await edit("GET", `${F}/items/${id}`)).data.item;
const anchor = async () => (await edit("GET", `${F}/anchor`)).data.anchor as string;
const changed = async (since: string) =>
  ((await edit("GET", `${F}/changes?since=${encodeURIComponent(since)}`)).data.items as { id: string }[]).map((i) => i.id).sort();

describe("POST /knowledge/tags/color", () => {
  it("colors a used tag (case ignored), shows it on the list and the files, and tells the devices", async () => {
    const a = await upload("a.pdf", ["Steuer", "2025"]);
    const b = await upload("b.pdf", ["steuer"]);
    const c = await upload("c.pdf", ["2025"]);
    expect(a.tagColors).toBeUndefined();
    const since = await anchor();
    const res = await edit("POST", "/knowledge/tags/color", { tag: "Steuer", color: "red" });
    expect(res.status).toBe(200);
    expect(res.data.tags).toEqual([
      { tag: "2025", count: 2 },
      { tag: "Steuer", count: 1, color: "red" },
      { tag: "steuer", count: 1, color: "red" },
    ]);
    expect((await item(a.id)).tagColors).toEqual({ Steuer: "red" });
    expect((await item(b.id)).tagColors).toEqual({ steuer: "red" });
    expect((await item(c.id)).tagColors).toBeUndefined();
    expect(await changed(since)).toEqual([a.id, b.id].sort());
    // The same again changes nothing.
    const again = await anchor();
    await edit("POST", "/knowledge/tags/color", { tag: "Steuer", color: "red" });
    expect(await changed(again)).toEqual([]);
    // Taken off.
    await edit("POST", "/knowledge/tags/color", { tag: "STEUER", color: null });
    expect((await item(a.id)).tagColors).toBeUndefined();
    expect((await edit("GET", "/knowledge/tags")).data.tags).toEqual([
      { tag: "2025", count: 2 },
      { tag: "Steuer", count: 1 },
      { tag: "steuer", count: 1 },
    ]);
  });

  it("colors a tag no file has yet; checks the color and the tag; editors only", async () => {
    await edit("POST", "/knowledge/tags", { tag: "Leer" });
    expect((await edit("POST", "/knowledge/tags/color", { tag: "Leer", color: "blue" })).data.tags).toEqual([{ tag: "Leer", count: 0, color: "blue" }]);
    const later = await upload("later.pdf", ["leer"]);
    expect(later.tagColors).toEqual({ leer: "blue" });
    expect((await edit("POST", "/knowledge/tags/color", { tag: "Nirgends", color: "blue" })).status).toBe(404);
    expect((await edit("POST", "/knowledge/tags/color", { tag: "Leer", color: "pink" })).status).toBe(400);
    expect((await view("POST", "/knowledge/tags/color", { tag: "Leer", color: "red" })).status).toBe(403);
    expect((await edit("GET", "/knowledge/tags/color")).status).toBe(405);
    const handler = createFamilyApi([handleDisabledModules, handleKnowledge], { db, appUrl: "http://ohana.test", now: () => NOW });
    const token = createToken(db, { userId: editorId, kind: "api", familyId }, NOW).token;
    const byAgent = await handler(
      new Request(`http://ohana.test/api/v1/families/${familyId}/knowledge/tags/color`, {
        method: "POST",
        headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
        body: JSON.stringify({ tag: "Leer", color: "red" }),
      }),
    );
    expect(byAgent.status).toBe(403);
  });

  it("a renamed tag keeps its color; merged, the target keeps its own or takes it; removed, it goes", async () => {
    const a = await upload("a.pdf", ["Alt"]);
    const b = await upload("b.pdf", ["Ziel"]);
    await edit("POST", "/knowledge/tags/color", { tag: "Alt", color: "green" });
    await edit("POST", "/knowledge/tags/rename", { from: "Alt", to: "Neu" });
    expect((await item(a.id)).tagColors).toEqual({ Neu: "green" });
    // Into a tag without a color, which files have already: they show the color, and hear of it.
    const since = await anchor();
    await edit("POST", "/knowledge/tags/rename", { from: "Neu", to: "Ziel" });
    expect((await item(b.id)).tagColors).toEqual({ Ziel: "green" });
    expect(await changed(since)).toEqual([a.id, b.id].sort());
    // Into one with its own color: that stays.
    await upload("c.pdf", ["Rot"]);
    await edit("POST", "/knowledge/tags/color", { tag: "Rot", color: "red" });
    await edit("POST", "/knowledge/tags/rename", { from: "Rot", to: "Ziel" });
    expect((await edit("GET", "/knowledge/tags")).data.tags).toEqual([{ tag: "Ziel", count: 3, color: "green" }]);
    await edit("POST", "/knowledge/tags/remove", { tag: "Ziel" });
    expect((await edit("GET", "/knowledge/tags")).data.tags).toEqual([]);
  });
});

describe("Finder's colors (tagColors)", () => {
  it("are taken for tags the family hasn't colored, never over the family's", async () => {
    const a = await upload("a.pdf", ["Bank"]);
    await edit("POST", "/knowledge/tags/color", { tag: "Bank", color: "blue" });
    const res = await edit("PATCH", `${F}/items/${a.id}`, { finderTags: ["Bank", "Auto"], tagColors: { Bank: "red", Auto: "orange", Fremd: "red", Seltsam: 9 } });
    expect(res.status).toBe(200);
    expect(res.data.item.tags).toEqual(["Bank", "Auto"]);
    expect(res.data.item.tagColors).toEqual({ Bank: "blue", Auto: "orange" });
    // Fremd isn't one of its tags: no entry for it.
    expect((await edit("GET", "/knowledge/tags")).data.tags.map((t: { tag: string }) => t.tag)).toEqual(["Auto", "Bank"]);
    expect((await edit("PATCH", `${F}/items/${a.id}`, { tags: ["Bank"], tagColors: [] })).status).toBe(400);
  });

  it("an upload's tagColors too", async () => {
    const b = await upload("b.pdf", [], { finderTags: JSON.stringify(["Urlaub"]), tagColors: JSON.stringify({ Urlaub: "yellow" }) });
    expect(b.tagColors).toEqual({ Urlaub: "yellow" });
    const res = await edit("PUT", `${F}/upload?${query({ name: "c.pdf", hash: sha("c.pdf"), tagColors: "{" })}`, "c.pdf");
    expect(res.status).toBe(400);
  });
});
