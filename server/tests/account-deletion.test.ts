// Deleting one's own account (lib/auth/account-deletion.ts): from the app with the password, on the
// server's account page with the password or a passkey; what goes with it, and the last
// administrator, who can't. Runs on the process-wide database, here an in-memory one (the pages
// use it).

import { randomUUID } from "node:crypto";
import { existsSync } from "node:fs";
import { join } from "node:path";
import { eq } from "drizzle-orm";
import { migrate } from "drizzle-orm/better-sqlite3/migrator";
import { afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";

vi.hoisted(() => {
  process.env.DATABASE_FILE = ":memory:";
  delete process.env.APP_URL;
  delete process.env.WEBAUTHN_ORIGIN;
  delete process.env.WEBAUTHN_RP_ID;
});

import { createApp } from "@/http/app";
import { deleteUser } from "@/lib/admin/users";
import { LAST_ADMIN } from "@/lib/auth/account-deletion";
import { handleAccountApp } from "@/lib/auth/app-routes";
import { hashPassword } from "@/lib/auth/password";
import { beginAddPasskey, completeAddPasskey } from "@/lib/auth/passkey-management";
import { MAX_FAILURES } from "@/lib/auth/rate-limit";
import { createToken } from "@/lib/auth/tokens";
import { db } from "@/lib/db";
import {
  aiSettings, authTokens, chats, chores, deletedFamilies, families, familyMembers, familyPeople, healthNotified, healthRecords, kbFolders, kbNodes, passkeyCredentials, rateLimits, recipes, users,
} from "@/lib/db/schema";
import { getRole } from "@/lib/families/roles";
import { writeMediaFile } from "@/lib/meals/images/storage";
import { allowDocuments } from "@/lib/test/assistant";
import { Authenticator } from "@/lib/test/authenticator";
import { Browser, ORIGIN } from "@/lib/test/browser";
import { NOW, makeFamily, makeUser } from "@/lib/test/factories";
import { filesCaller, mediaFolder } from "@/lib/test/files";

const PASSWORD = "correct horse battery";
const app = createApp({ db });
let hash: string;
let media: ReturnType<typeof mediaFolder>;

beforeAll(async () => {
  migrate(db, { migrationsFolder: "./drizzle" });
  hash = await hashPassword(PASSWORD);
});

beforeEach(() => {
  media = mediaFolder();
});

afterEach(() => {
  media.clean();
  for (const table of [families, users, rateLimits, deletedFamilies]) db.delete(table).run();
});

type Res = { status: number; data: any }; // eslint-disable-line @typescript-eslint/no-explicit-any

const user = (name: string, args: Parameters<typeof makeUser>[1] = {}) => makeUser(db, { name, email: `${name.toLowerCase()}@x.test`, password: hash, ...args });
const tokenOf = (userId: string) => createToken(db, { userId, kind: "api", name: "iPhone (app)" }, NOW).token;
const exists = (userId: string) => !!db.select().from(users).where(eq(users.id, userId)).get();

/** /me/account as the app calls it. */
async function account(token: string, method = "GET", body?: unknown): Promise<Res> {
  const res = await handleAccountApp(
    db,
    new Request("http://ohana.test/api/v1/me/account", {
      method,
      headers: { authorization: `Bearer ${token}`, ...(body !== undefined ? { "content-type": "application/json" } : {}) },
      body: body !== undefined ? JSON.stringify(body) : undefined,
    }),
    ["account"],
    NOW,
  );
  return { status: res.status, data: await res.json() };
}
const remove = (token: string, currentPassword: unknown = PASSWORD) => account(token, "DELETE", { currentPassword });

/** A software passkey added to the account. */
async function addPasskey(userId: string) {
  const key = new Authenticator(ORIGIN);
  const { options, ceremony } = await beginAddPasskey(db, userId, "localhost");
  await completeAddPasskey(db, { userId, responseJson: JSON.stringify(await key.register(options)), deviceName: "Key" }, ceremony, "localhost", NOW);
  return key;
}

describe("from the app", () => {
  it("deletes the account with everything of its own, and the family stays with a new editor", async () => {
    user("Admin", { isAdmin: true });
    const anna = user("Anna");
    const ben = user("Ben");
    const family = makeFamily(db, anna.id, [{ userId: ben.id, role: "viewer" }]);
    const photo = writeMediaFile(`members/${family.id}/${anna.id}_1.webp`, Buffer.from("photo"));
    db.update(familyMembers).set({ photo }).where(eq(familyMembers.userId, anna.id)).run();
    await addPasskey(anna.id);
    allowDocuments(db, family.id, anna.id);
    db.insert(chats).values({ id: "c1", familyId: family.id, userId: anna.id, createdAt: NOW, updatedAt: NOW }).run();
    db.insert(healthRecords).values({ id: "h1", familyId: family.id, memberUserId: anna.id, code: "td", status: "done", createdAt: NOW, updatedAt: NOW }).run();
    db.insert(healthNotified).values({ familyId: family.id, memberId: anna.id, key: "td", sentAt: NOW }).run();
    db.insert(chores).values({ id: "ch1", familyId: family.id, title: "Bins", day: "2026-11-01", part: "day", assigneeUserId: anna.id, createdById: anna.id, createdAt: NOW, updatedAt: NOW }).run();
    const token = tokenOf(anna.id);

    expect((await account(token)).data.deletion).toEqual({ confirm: "password", blocked: null, families: [{ id: family.id, name: "Krug", deleted: false }] });
    expect(await remove(token)).toEqual({ status: 200, data: { ok: true } });

    expect(exists(anna.id)).toBe(false);
    for (const [table, column] of [[authTokens, authTokens.userId], [passkeyCredentials, passkeyCredentials.userId], [chats, chats.userId], [healthRecords, healthRecords.memberUserId], [healthNotified, healthNotified.memberId]] as const) {
      expect(db.select().from(table).where(eq(column, anna.id)).all()).toEqual([]);
    }
    expect(existsSync(join(media.dir, photo))).toBe(false);
    expect(getRole(db, family.id, ben.id)).toBe("editor");
    expect(db.select().from(chores).get()).toMatchObject({ title: "Bins", assigneeUserId: null, createdById: null });
    // The family keeps the consent she gave, without her.
    expect(db.select().from(aiSettings).get()).toMatchObject({ documentsConsentHost: "mock.test", documentsConsentById: null });
    // The token is dead.
    expect((await account(token)).status).toBe(401);
  });

  it("takes the families nobody else is in along, with their files", async () => {
    user("Admin", { isAdmin: true });
    const anna = user("Anna");
    const ben = user("Ben");
    const alone = makeFamily(db, anna.id);
    const shared = makeFamily(db, ben.id, [{ userId: anna.id, role: "viewer" }]);
    db.update(families).set({ name: "Alone" }).where(eq(families.id, alone.id)).run();
    // A child without an account is no member who could keep it.
    db.insert(familyPeople).values({ id: randomUUID(), familyId: alone.id, name: "Mia", color: "teal", createdAt: NOW }).run();
    const file = await filesCaller(db, alone.id, anna.id)("PUT", "/knowledge/files/upload?name=a.pdf", "contents");
    expect(file.status).toBe(201);
    const image = writeMediaFile("recipes/r1_1.webp", Buffer.from("cake"));
    db.insert(recipes).values({ id: "r1", familyId: alone.id, title: "Cake", listType: "KNOWN", image, createdAt: NOW, updatedAt: NOW } as typeof recipes.$inferInsert).run();
    expect(existsSync(join(media.dir, "files", alone.id))).toBe(true);
    const token = tokenOf(anna.id);

    expect((await account(token)).data.deletion.families).toEqual([
      { id: alone.id, name: "Alone", deleted: true },
      { id: shared.id, name: "Krug", deleted: false },
    ]);
    expect((await remove(token)).status).toBe(200);

    expect(db.select({ id: families.id }).from(families).all()).toEqual([{ id: shared.id }]);
    for (const table of [familyPeople, kbNodes, kbFolders, recipes]) expect(db.select().from(table).all()).toEqual([]);
    expect(existsSync(join(media.dir, "files", alone.id))).toBe(false);
    expect(existsSync(join(media.dir, image))).toBe(false);
    expect(db.select().from(deletedFamilies).all()).toEqual([]); // nothing left to finish
    expect(getRole(db, shared.id, ben.id)).toBe("editor");
  });

  it("needs the right password, and too many wrong ones lock it", async () => {
    user("Admin", { isAdmin: true });
    const anna = user("Anna");
    const token = tokenOf(anna.id);
    expect(await remove(token, "wrong")).toEqual({ status: 400, data: { error: "Current password is incorrect." } });
    expect((await account(token, "DELETE", {})).status).toBe(400);
    expect((await remove(token, { a: 1 })).status).toBe(400);
    for (let i = 3; i < MAX_FAILURES; i++) await remove(token, "wrong");
    expect((await remove(token)).status).toBe(429);
    expect(exists(anna.id)).toBe(true);
  });

  it("sends an account without a password to the account page", async () => {
    user("Admin", { isAdmin: true });
    const anna = user("Anna", { password: "" });
    const token = tokenOf(anna.id);
    expect((await account(token)).data.deletion.confirm).toBe("passkey");
    expect((await remove(token, "")).status).toBe(400);
    expect(exists(anna.id)).toBe(true);
  });

  it("isn't for an agent token", async () => {
    user("Admin", { isAdmin: true });
    const anna = user("Anna");
    const family = makeFamily(db, anna.id);
    const { token } = createToken(db, { userId: anna.id, kind: "api", familyId: family.id }, NOW);
    expect((await remove(token)).status).toBe(403);
    expect(exists(anna.id)).toBe(true);
  });

  it("is refused to the last administrator, the only account too", async () => {
    const anna = user("Anna", { isAdmin: true });
    const token = tokenOf(anna.id);
    const refused = async () => {
      expect((await account(token)).data.deletion.blocked).toBe("last_admin");
      expect(await remove(token)).toEqual({ status: 409, data: { error: LAST_ADMIN } });
      expect(exists(anna.id)).toBe(true);
    };
    await refused();
    const ben = user("Ben");
    await refused();
    // One who never signed in can't administrate yet.
    db.update(users).set({ isAdmin: true, onboardingStep: "SET_CREDENTIALS" }).where(eq(users.id, ben.id)).run();
    await refused();
    db.update(users).set({ onboardingStep: "COMPLETED" }).where(eq(users.id, ben.id)).run();
    expect((await account(token)).data.deletion.blocked).toBeNull();
    expect((await remove(token)).status).toBe(200);
    // Now Ben is the last one.
    expect((await remove(tokenOf(ben.id))).status).toBe(409);
  });

  it("an administrator's route still isn't for oneself, and keeps the families", () => {
    const admin = user("Admin", { isAdmin: true });
    user("Ben", { isAdmin: true });
    const anna = user("Anna");
    makeFamily(db, anna.id);
    expect(() => deleteUser(db, admin.id, admin.id)).toThrow(/own account/);
    deleteUser(db, admin.id, anna.id);
    expect(db.select().from(families).all()).toHaveLength(1);
  });
});

describe("on the server's account page", () => {
  async function signedIn(name: string) {
    const browser = new Browser(app);
    expect((await browser.post("/api/auth/login", { email: `${name.toLowerCase()}@x.test`, password: PASSWORD })).status).toBe(200);
    return browser;
  }

  it("says what goes, and deletes with the password", async () => {
    user("Admin", { isAdmin: true });
    const anna = user("Anna");
    makeFamily(db, anna.id);
    const browser = await signedIn("Anna");
    const html = await (await browser.get("/account?state=state-1234")).text();
    expect(html).toContain('data-form="delete-account" data-confirm="password"');
    expect(html).toContain("you are its only member");
    expect((await browser.post("/api/auth/delete-account", { currentPassword: PASSWORD }, { origin: "https://evil.example" })).status).toBe(403);
    expect(await browser.post("/api/auth/delete-account", { currentPassword: "wrong" })).toMatchObject({ status: 400, data: { message: "Current password is incorrect." } });
    expect((await browser.post("/api/auth/delete-account")).status).toBe(400);
    expect(exists(anna.id)).toBe(true);
    expect((await browser.post("/api/auth/delete-account", { currentPassword: PASSWORD })).status).toBe(200);
    expect(exists(anna.id)).toBe(false);
    expect(browser.cookies.has("ohana_session")).toBe(false);
    expect((await browser.get("/account")).headers.get("location")).toMatch(/^\/login/);
  });

  it("deletes with a passkey, an account without a password only so", async () => {
    user("Admin", { isAdmin: true });
    const anna = user("Anna");
    const key = await addPasskey(anna.id);
    const browser = await signedIn("Anna");
    db.update(users).set({ password: "" }).where(eq(users.id, anna.id)).run();
    const html = await (await browser.get("/account")).text();
    expect(html).toContain('data-confirm="passkey"');
    expect((await browser.post("/api/auth/delete-account", { currentPassword: PASSWORD })).status).toBe(400);
    const complete = "/api/auth/webauthn/reauth/delete-account";
    expect((await browser.post(complete, { credential: "{}" })).status).toBe(400); // no ceremony
    // Someone else's passkey.
    const ben = await addPasskey(user("Ben").id);
    const other = (await browser.post("/api/auth/webauthn/reauth/begin")).data;
    expect((await browser.post(complete, { credential: JSON.stringify(await ben.signIn({ ...other, allowCredentials: [] })) })).status).toBe(400);
    expect(exists(anna.id)).toBe(true);
    const options = (await browser.post("/api/auth/webauthn/reauth/begin")).data;
    const res = await browser.post(complete, { credential: JSON.stringify(await key.signIn(options)) });
    expect([res.status, res.data]).toEqual([200, { ok: true }]);
    expect(exists(anna.id)).toBe(false);
    expect(browser.cookies.has("ohana_session")).toBe(false);
  });

  it("tells the last administrator why not, and refuses with the password and a passkey", async () => {
    const anna = user("Anna", { isAdmin: true });
    const key = await addPasskey(anna.id);
    const browser = await signedIn("Anna");
    const html = await (await browser.get("/account")).text();
    expect(html).toContain("You are the only administrator of this server");
    expect(html).not.toContain('data-form="delete-account"');
    expect((await browser.post("/api/auth/delete-account", { currentPassword: PASSWORD })).status).toBe(409);
    const options = (await browser.post("/api/auth/webauthn/reauth/begin")).data;
    expect((await browser.post("/api/auth/webauthn/reauth/delete-account", { credential: JSON.stringify(await key.signIn(options)) })).status).toBe(409);
    expect(exists(anna.id)).toBe(true);
  });

  it("is refused without a session", async () => {
    const browser = new Browser(app);
    expect((await browser.post("/api/auth/delete-account", { currentPassword: PASSWORD })).status).toBe(401);
    expect((await browser.post("/api/auth/webauthn/reauth/delete-account", { credential: "{}" })).status).toBe(401);
  });
});
