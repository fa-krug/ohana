// The photos' smaller variants (lib/meals/images/variants.ts): their sizes, who gets them, that each
// is made once and kept, and that they go with their photo.

import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { eq } from "drizzle-orm";
import { migrate } from "drizzle-orm/better-sqlite3/migrator";
import sharp, { type Sharp } from "sharp";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

vi.hoisted(() => {
  process.env.DATABASE_FILE = ":memory:"; // the process-wide database, for the route
});

import { createApp } from "@/http/app";
import { createToken } from "@/lib/auth/tokens";
import { db as processDb } from "@/lib/db";
import { familyMembers, recipes } from "@/lib/db/schema";
import { deleteFamily } from "@/lib/families/manage";
import { cleanup } from "@/lib/maintenance/cleanup";
import { listMedia } from "@/lib/maintenance/s3/media";
import { isBackedUp } from "@/lib/maintenance/s3/objects";
import { serveImage } from "@/lib/meals/images/serve";
import { deleteImageFile, deleteVariants, writeMediaFile, writeRecipeImage } from "@/lib/meals/images/storage";
import { removeRecipeImage, setRecipeImage } from "@/lib/meals/recipes/images";
import { deleteRecipe } from "@/lib/meals/recipes/mutations";
import { createTestDb } from "@/lib/test/db";
import { NOW, makeFamily, makeUser } from "@/lib/test/factories";

const HOUR = 60 * 60 * 1000;

let dir: string;
beforeEach(() => {
  dir = mkdtempSync(join(tmpdir(), "ohana-variants-"));
  process.env.MEDIA_ROOT = dir;
});
afterEach(() => {
  vi.restoreAllMocks();
  delete process.env.MEDIA_ROOT;
  rmSync(dir, { recursive: true, force: true });
});

const image = (width: number, height: number) =>
  sharp({ create: { width, height, channels: 3, background: "blue" } }).webp({ quality: 85 }).toBuffer();

async function setup(width = 1024, height = 768, db = createTestDb()) {
  const member = makeUser(db);
  const stranger = makeUser(db);
  const family = makeFamily(db, member.id);
  makeFamily(db, stranger.id);
  const webp = await image(width, height);
  const rel = writeRecipeImage("r1", webp, new Date(1000));
  db.insert(recipes)
    .values({ id: "r1", familyId: family.id, title: "Soup", listType: "KNOWN", image: rel, createdAt: NOW, updatedAt: NOW })
    .run();
  const get = async (size?: string, path = rel) => {
    const res = await serveImage(db, member.id, path, size);
    return { res, bytes: Buffer.from(await res.arrayBuffer()) };
  };
  return { db, member, stranger, family, rel, webp, get };
}

const variant = (size: number, rel: string) => join(dir, "variants", String(size), rel);
const dimensions = async (bytes: Buffer) => {
  const { width, height, format } = await sharp(bytes).metadata();
  return { width, height, format };
};
function put(path: string, content = "x"): string {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, content);
  return path;
}

describe("a photo's size", () => {
  it("is the longest side of a smaller WebP, with the full photo's headers", async () => {
    const { get } = await setup();
    const small = await get("200");
    expect(await dimensions(small.bytes)).toEqual({ width: 200, height: 150, format: "webp" });
    expect(small.res.headers.get("Content-Type")).toBe("image/webp");
    expect(small.res.headers.get("Cache-Control")).toBe("private, max-age=31536000, immutable");
    expect(await dimensions((await get("800")).bytes)).toEqual({ width: 800, height: 600, format: "webp" });
  });

  it("counts the height of an upright photo", async () => {
    const { get } = await setup(600, 1000);
    expect(await dimensions((await get("200")).bytes)).toMatchObject({ width: 120, height: 200 });
  });

  it("is the full photo's for a size there isn't", async () => {
    const { get, webp } = await setup();
    for (const size of [undefined, "", "400", "0200", "200px", "-1", "../200"]) {
      const { res, bytes } = await get(size);
      expect(res.status).toBe(200);
      expect(bytes.equals(webp)).toBe(true);
    }
    expect(existsSync(join(dir, "variants"))).toBe(false);
  });

  it("never enlarges: a photo no larger is served as it is", async () => {
    const { get, webp } = await setup(512, 512);
    expect((await get("800")).bytes.equals(webp)).toBe(true);
    expect(existsSync(join(dir, "variants"))).toBe(false);
    expect(await dimensions((await get("200")).bytes)).toMatchObject({ width: 200, height: 200 });
  });

  it("works for members' photos, through the route", async () => {
    migrate(processDb, { migrationsFolder: "./drizzle" });
    const { db, member, stranger, family } = await setup(1024, 768, processDb);
    const rel = writeMediaFile(`members/${family.id}/${member.id}_1.webp`, await image(512, 512));
    db.update(familyMembers).set({ photo: rel }).where(eq(familyMembers.userId, member.id)).run();
    const app = createApp({ db });
    const get = (userId: string) => {
      const { token } = createToken(db, { userId, kind: "api" }, new Date());
      return app.request(`/api/images/${rel}?size=200`, { headers: { Authorization: `Bearer ${token}` } });
    };
    const res = await get(member.id);
    expect(res.status).toBe(200);
    expect(await dimensions(Buffer.from(await res.arrayBuffer()))).toMatchObject({ width: 200, height: 200 });
    expect((await get(stranger.id)).status).toBe(404);
  });
});

describe("access", () => {
  it("is checked before anything is made", async () => {
    const { db, stranger, rel } = await setup();
    expect((await serveImage(db, stranger.id, rel, "200")).status).toBe(404);
    expect((await serveImage(db, null, rel, "200")).status).toBe(401);
    expect(existsSync(join(dir, "variants"))).toBe(false);
  });

  it("is refused to a variant, kept or not, by its own path", async () => {
    const { get, rel, db, stranger } = await setup();
    await get("200");
    expect((await get(undefined, `variants/200/${rel}`)).res.status).toBe(404);
    expect((await serveImage(db, stranger.id, rel, "200")).status).toBe(404);
  });
});

describe("a variant", () => {
  it("is made once and kept", async () => {
    const { get, rel } = await setup();
    const first = await get("200");
    const file = variant(200, rel);
    expect(readFileSync(file).equals(first.bytes)).toBe(true);
    const { mtimeMs, ino } = statSync(file);
    expect((await get("200")).bytes.equals(first.bytes)).toBe(true);
    expect(statSync(file)).toMatchObject({ mtimeMs, ino });
    // What is kept is what is served.
    writeFileSync(file, "kept");
    expect((await get("200")).bytes.toString()).toBe("kept");
  });

  it("is made once for requests at the same time, without leaving temporary files", async () => {
    const { get, rel } = await setup();
    const toBuffer = vi.spyOn(sharp.prototype, "toBuffer");
    const all = await Promise.all(Array.from({ length: 5 }, () => get("200")));
    expect(toBuffer).toHaveBeenCalledTimes(1);
    for (const { bytes } of all) expect(bytes.equals(all[0].bytes)).toBe(true);
    expect(readdirSync(dirname(variant(200, rel)))).toEqual(["r1_1000.webp"]);
  });

  it("that can't be made or stored gives the full photo", async () => {
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const { get, webp, rel } = await setup();
    put(join(dir, "variants"), "a file in the way");
    const { res, bytes } = await get("200");
    expect(res.status).toBe(200);
    expect(bytes.equals(webp)).toBe(true);
    writeFileSync(join(dir, rel), "not an image");
    expect((await get("800")).bytes.toString()).toBe("not an image");
    expect(warn).toHaveBeenCalledTimes(2);
  });

  it("is none when the photo's file is gone", async () => {
    const { get, rel } = await setup();
    rmSync(join(dir, rel));
    expect((await get("200")).res.status).toBe(404);
  });
});

describe("deleting", () => {
  const both = async (t: Awaited<ReturnType<typeof setup>>) => {
    await t.get("200");
    await t.get("800");
    expect([200, 800].map((s) => existsSync(variant(s, t.rel)))).toEqual([true, true]);
  };
  const gone = (rel: string) => expect([200, 800].map((s) => existsSync(variant(s, rel)))).toEqual([false, false]);

  it("a recipe's photo deletes its variants", async () => {
    const t = await setup();
    await both(t);
    removeRecipeImage(t.db, t.family.id, "r1");
    gone(t.rel);
  });

  it("replacing it does too", async () => {
    const t = await setup();
    await both(t);
    await setRecipeImage(t.db, t.family.id, "r1", await image(900, 900), NOW);
    gone(t.rel);
  });

  it("the recipe does too", async () => {
    const t = await setup();
    await both(t);
    deleteRecipe(t.db, t.family.id, "r1");
    gone(t.rel);
  });

  it("the family does too, its recipes' and its members'", async () => {
    const t = await setup();
    await both(t);
    const photo = writeMediaFile(`members/${t.family.id}/${t.member.id}_1.webp`, await image(512, 512));
    t.db.update(familyMembers).set({ photo }).where(eq(familyMembers.userId, t.member.id)).run();
    await t.get("200", photo);
    expect(existsSync(variant(200, photo))).toBe(true);
    deleteFamily(t.db, { id: t.member.id }, t.family.id);
    gone(t.rel);
    expect(existsSync(dirname(variant(200, photo)))).toBe(false);
  });

  it("while a variant is being made keeps none", async () => {
    const t = await setup();
    const { toBuffer } = sharp.prototype;
    vi.spyOn(sharp.prototype, "toBuffer").mockImplementation(async function (this: Sharp) {
      const bytes = await toBuffer.call(this);
      deleteImageFile(t.rel);
      return bytes;
    } as never);
    expect((await t.get("200")).res.status).toBe(200);
    expect(readdirSync(dirname(variant(200, t.rel)))).toEqual([]);
  });

  it("no path deletes more than its own variants", async () => {
    const t = await setup();
    await both(t);
    for (const path of ["", ".", "..", "../800", "../..", "recipes/nope.webp"]) deleteVariants(path);
    expect([200, 800].map((s) => existsSync(variant(s, t.rel)))).toEqual([true, true]);
  });
});

describe("the cleanup", () => {
  it("sweeps variants without a photo and old temporary files, once an hour", async () => {
    const t = await setup();
    await t.get("200");
    const unreferred = writeMediaFile("recipes/old_1.webp", await image(900, 900));
    const strays = [variant(200, "recipes/gone_1.webp"), variant(800, unreferred), variant(400, t.rel)].map((p) => put(p));
    const oldTemp = put(variant(200, "recipes/.a.tmp"));
    const newTemp = put(variant(200, "recipes/.b.tmp"));
    const now = new Date();
    utimesSync(oldTemp, new Date(now.getTime() - 2 * HOUR), new Date(now.getTime() - 2 * HOUR));
    expect(cleanup(t.db, now).variants).toBe(4);
    for (const path of [...strays, oldTemp]) expect(existsSync(path)).toBe(false);
    expect(existsSync(newTemp)).toBe(true);
    expect(existsSync(variant(200, t.rel))).toBe(true);
    expect(existsSync(join(dir, unreferred))).toBe(true);

    // A photo whose file is gone although the recipe has it.
    rmSync(join(dir, t.rel));
    expect(cleanup(t.db, new Date(now.getTime() + 60_000)).variants).toBe(0);
    cleanup(t.db, new Date(now.getTime() + HOUR));
    expect(existsSync(variant(200, t.rel))).toBe(false);
  });
});

describe("the backup", () => {
  it("leaves the variants out", async () => {
    const t = await setup();
    await t.get("200");
    expect(isBackedUp(`variants/200/${t.rel}`)).toBe(false);
    expect((await listMedia(dir)).map((f) => f.path)).toEqual([t.rel]);
  });
});
