// The server's settings (lib/settings/): what administrators change in the app instead of the
// environment. Checked one by one, taken over from the environment once, seen by the other process
// within seconds, in effect where they are used, and the admin API (lib/admin/settings-routes.ts).

import { randomBytes } from "node:crypto";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import Database from "better-sqlite3";
import { eq } from "drizzle-orm";
import { drizzle } from "drizzle-orm/better-sqlite3";
import { migrate } from "drizzle-orm/better-sqlite3/migrator";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { handleAdminApp } from "@/lib/admin/app-routes";
import { leaseMs } from "@/lib/appointments/tasks";
import { requestTimeoutMs } from "@/lib/appointments/http";
import { getRpName } from "@/lib/auth/config";
import { createToken } from "@/lib/auth/tokens";
import type { Db } from "@/lib/db";
import * as schema from "@/lib/db/schema";
import { backupState, serverSettings as settingsTable } from "@/lib/db/schema";
import { addPerson } from "@/lib/families/people";
import { healthNotifications } from "@/lib/health/notify";
import { S3BackupRunner } from "@/lib/maintenance/s3/backup";
import { backupConfigured } from "@/lib/maintenance/s3/config";
import { keyId } from "@/lib/maintenance/s3/crypto";
import { pushRelayUrl } from "@/lib/push/config";
import { moduleEnabled, serverInfo } from "@/lib/server-info";
import { manageTimeZone, serverSettings } from "@/lib/settings/current";
import { takeOverEnvironment } from "@/lib/settings/env";
import { DEFAULT_SETTINGS } from "@/lib/settings/schema";
import { checkPatch, getSettings, resetSettings, saveSettings, SETTINGS_CHECK_MS, SettingsError, setSettings } from "@/lib/settings/store";
import { createTestDb } from "@/lib/test/db";
import { NOW, makeFamily, makeUser } from "@/lib/test/factories";
import { fakePush } from "@/lib/test/push";
import { FakeS3, s3Error } from "@/lib/test/s3";

type Res = { status: number; data: any };

const S3 = {
  endpoint: "https://s3.test", bucket: "family-backup", region: "eu-test-1", prefix: "ohana", pathStyle: true,
  accessKeyId: "TESTID", secretAccessKey: "test-only",
};

let db: Db;
beforeEach(() => {
  db = createTestDb();
});
afterEach(() => {
  resetSettings();
});

describe("the settings' schema", () => {
  it("has today's defaults", () => {
    const s = getSettings(db);
    expect(s).toEqual(DEFAULT_SETTINGS);
    expect(s.backup).toMatchObject({ keep: 14, hour: 3, s3: { endpoint: null, region: "us-east-1", pathStyle: true } });
    expect(s.notifications).toEqual({ notifyHour: 7, digestWeekday: 0, digestHour: 18, digestGeocode: true });
    expect(s.services).toEqual({ pushRelayUrl: "https://ohana-push.fa-krug.de", holidaysUrl: "https://openholidaysapi.org", aiAllowPrivateEndpoint: false });
    expect(s.advanced).toMatchObject({ workerTickSeconds: 60, assistantTickMs: 1000, apptTickSeconds: 15, doctolibConcurrency: 5 });
  });

  it("checks every field and says which are wrong", () => {
    const wrong = (patch: unknown) => {
      try {
        checkPatch(patch);
        return null;
      } catch (err) {
        return (err as SettingsError).fields;
      }
    };
    expect(wrong({ backup: { keep: 400, hour: 3.5 }, timeZone: "Mars/Olympus" })).toEqual({
      "backup.keep": "must be between 0 and 365",
      "backup.hour": "must be a whole number",
      timeZone: "must be a time zone like Europe/Berlin",
    });
    expect(wrong({ modules: { disabled: ["finance", "calendar"] } })).toEqual({ "modules.disabled": expect.stringContaining("may only name") });
    expect(wrong({ services: { pushRelayUrl: "ftp://x", holidaysUrl: "https://u:p@x.example" } })).toEqual({
      "services.pushRelayUrl": expect.stringContaining("http(s) address"),
      "services.holidaysUrl": expect.stringContaining("http(s) address"),
    });
    expect(wrong({ backup: { s3: { endpoint: "s3.example.com", bucket: "no spaces", prefix: "../x", encryptionKey: "short" } } })).toEqual({
      "backup.s3.endpoint": expect.any(String),
      "backup.s3.bucket": "isn't a bucket's name",
      "backup.s3.prefix": "must be a plain folder like ohana",
      "backup.s3.encryptionKey": expect.stringContaining("32 random bytes"),
    });
    expect(wrong({ advanced: { assistantTickMs: 50 }, passkeys: { rpName: "" } })).toEqual({
      "advanced.assistantTickMs": "must be between 200 and 60000",
      "passkeys.rpName": "must be 1 to 64 characters",
    });
    expect(wrong({ nonsense: 1, backup: { s3: { color: "red" } } })).toEqual({ nonsense: "isn't a setting", "backup.s3.color": "isn't a setting" });
    // Cleaned: the slash at the end, blanks; the read-only fields an app sends back are ignored.
    const ok = checkPatch({
      services: { pushRelayUrl: "https://push.example/ ", holidaysUrl: "" },
      backup: { s3: { endpoint: "https://s3.example.com/", accessKeyId: "  ", prefix: "/a/b/", hasSecretAccessKey: true, encryptionKeyId: "x" } },
      modules: { disabled: ["health", "finance", "health"] },
      timeZone: "Asia/Tokyo",
    });
    expect(Object.fromEntries(ok)).toEqual({
      "services.pushRelayUrl": "https://push.example",
      "services.holidaysUrl": "",
      "backup.s3.endpoint": "https://s3.example.com",
      "backup.s3.accessKeyId": null,
      "backup.s3.prefix": "a/b",
      "modules.disabled": ["finance", "health"],
      timeZone: "Asia/Tokyo",
    });
  });

  it("saves only what changed, keeps the storage whole and the secrets sealed", () => {
    const admin = makeUser(db, { isAdmin: true });
    expect(() => saveSettings(db, { backup: { s3: { endpoint: "https://s3.test" } } })).toThrow(SettingsError);
    expect(() => saveSettings(db, { backup: { s3: { endpoint: "https://s3.test" } } }))
      .toThrow("backup.s3: The backup isn't set up completely: bucket, access key ID, secret access key missing");
    const saved = saveSettings(db, { backup: { keep: 7, s3: S3 } }, { by: admin.id, now: NOW });
    expect(saved.backup.keep).toBe(7);
    const rows = db.select().from(settingsTable).all();
    expect(rows.map((r) => r.key).sort()).toEqual([
      "backup.keep", "backup.s3.accessKeyId", "backup.s3.bucket", "backup.s3.endpoint", "backup.s3.prefix", "backup.s3.region",
      "backup.s3.secretAccessKey",
    ]);
    expect(rows.every((r) => r.updatedById === admin.id)).toBe(true);
    const secret = rows.find((r) => r.key === "backup.s3.secretAccessKey")!.value;
    expect(secret).not.toContain("test-only");
    expect(JSON.parse(secret)).toMatch(/^v1:/);
    expect(backupConfigured()).toBe(true);
    // Not the same values again (no rows touched), and a change later always has a later time.
    const before = db.select().from(settingsTable).all();
    saveSettings(db, { backup: { keep: 7 } }, { now: NOW });
    expect(db.select().from(settingsTable).all()).toEqual(before);
    saveSettings(db, { backup: { keep: 8 } }, { now: NOW });
    const keep = db.select().from(settingsTable).all().find((r) => r.key === "backup.keep")!;
    expect(keep.updatedAt.getTime()).toBeGreaterThan(NOW.getTime());
    // Turned off: all four at once; a removed secret stays a row.
    saveSettings(db, { backup: { s3: { endpoint: null, bucket: null, accessKeyId: null, secretAccessKey: "" } } });
    expect(backupConfigured()).toBe(false);
    expect(db.select().from(settingsTable).all().find((r) => r.key === "backup.s3.secretAccessKey")!.value).toBe("null");
  });

  it("asks before the encryption key is changed or removed", () => {
    const key = randomBytes(32);
    saveSettings(db, { backup: { s3: { ...S3, encryptionKey: key.toString("base64") } } });
    expect(getSettings(db).backup.s3.encryptionKey).toBe(key.toString("base64"));
    // The same key (hex this time) is no change.
    saveSettings(db, { backup: { s3: { encryptionKey: key.toString("hex") } } });
    const other = randomBytes(32).toString("base64");
    expect(() => saveSettings(db, { backup: { s3: { encryptionKey: other } } })).toThrow(/new backup folder/);
    expect(() => saveSettings(db, { backup: { s3: { encryptionKey: null } } })).toThrow(/confirmEncryptionKeyChange/);
    saveSettings(db, { backup: { s3: { encryptionKey: other } } }, { confirmEncryptionKeyChange: true });
    expect(getSettings(db).backup.s3.encryptionKey).toBe(other);
  });
});

describe("the environment", () => {
  it("is taken over once, never over a row, and ignored afterwards with a warning", () => {
    const logs: string[] = [];
    const warnings: string[] = [];
    const key = randomBytes(32);
    const env = {
      BACKUP_KEEP: "5", NOTIFY_HOUR: "7", DISABLED_MODULES: "finance, Meals,unknown", PUSH_RELAY_URL: "",
      BACKUP_S3_ENDPOINT: "https://s3.test/", BACKUP_S3_BUCKET: "family-backup", BACKUP_S3_ACCESS_KEY_ID: "TESTID",
      BACKUP_S3_SECRET_ACCESS_KEY: "test-only", BACKUP_S3_ENCRYPTION_KEY: key.toString("hex"), BACKUP_S3_PATH_STYLE: "false",
      DIGEST_HOUR: "late", ASSISTANT_TICK_MS: "100", TZ: "Asia/Tokyo",
    };
    saveSettings(db, { notifications: { digestWeekday: 3 } });
    const first = takeOverEnvironment(db, { env, now: NOW, log: (m) => logs.push(m), warn: (m) => warnings.push(m) });
    expect(first.imported.sort()).toEqual([
      "ASSISTANT_TICK_MS", "BACKUP_KEEP", "BACKUP_S3_ACCESS_KEY_ID", "BACKUP_S3_BUCKET", "BACKUP_S3_ENCRYPTION_KEY", "BACKUP_S3_ENDPOINT",
      "BACKUP_S3_PATH_STYLE", "BACKUP_S3_SECRET_ACCESS_KEY", "DISABLED_MODULES", "PUSH_RELAY_URL",
    ]);
    // The default's value isn't written, but read no more.
    expect(first.ignored).toEqual(["NOTIFY_HOUR"]);
    expect(logs).toContain("BACKUP_KEEP now lives in the app's administration (Settings → Administration); the environment value was taken over and is no longer read");
    expect(warnings.join("\n")).toContain("DIGEST_HOUR isn't valid");
    expect(warnings.join("\n")).not.toContain("test-only");

    const s = getSettings(db);
    expect(s.backup.keep).toBe(5);
    expect(s.modules.disabled).toEqual(["finance", "meals"]);
    expect(s.services.pushRelayUrl).toBe("");
    expect(s.advanced.assistantTickMs).toBe(200);
    expect(s.backup.s3).toEqual({
      endpoint: "https://s3.test", bucket: "family-backup", region: "us-east-1", prefix: "", pathStyle: false, accessKeyId: "TESTID",
      secretAccessKey: "test-only", encryptionKey: key.toString("base64"),
    });
    // Sealed in the table.
    const raw = JSON.stringify(db.select().from(settingsTable).all());
    expect(raw).not.toContain("test-only");
    expect(raw).not.toContain(key.toString("base64"));
    expect(raw).not.toContain(key.toString("hex"));
    // The time zone stays the container's, the default.
    expect(s.timeZone).toBe(DEFAULT_SETTINGS.timeZone);

    // The administrators change one; the next start takes nothing over again.
    saveSettings(db, { backup: { keep: 9 } });
    const second = takeOverEnvironment(db, { env: { ...env, BACKUP_KEEP: "6" }, log: (m) => logs.push(m), warn: (m) => warnings.push(m) });
    expect(second.imported).toEqual([]);
    expect(second.ignored).toContain("BACKUP_KEEP");
    expect(warnings.at(-1)).toMatch(/is set in the environment but no longer read/);
    expect(getSettings(db, { force: true }).backup.keep).toBe(9);
    // A row the administrators wrote before is never overwritten.
    expect(getSettings(db).notifications.digestWeekday).toBe(3);
    expect(takeOverEnvironment(db, { env: { DIGEST_WEEKDAY: "5" }, log: () => {}, warn: null }).imported).toEqual([]);
    expect(getSettings(db, { force: true }).notifications.digestWeekday).toBe(3);
  });

  it("left over with the value in effect is only noted, not warned about", () => {
    // fa-krug's compose file before the settings moved into the app passed the defaults.
    const logs: string[] = [];
    const warnings: string[] = [];
    const env = { WEBAUTHN_RP_NAME: "Ohana", BACKUP_KEEP: "14", NOTIFY_HOUR: "9" };
    saveSettings(db, { notifications: { notifyHour: 9 } });
    const result = takeOverEnvironment(db, { env, log: (m) => logs.push(m), warn: (m) => warnings.push(m) });
    expect(result.imported).toEqual([]);
    expect(result.ignored.sort()).toEqual(["BACKUP_KEEP", "NOTIFY_HOUR", "WEBAUTHN_RP_NAME"]);
    expect(result.differing).toEqual([]);
    expect(warnings).toEqual([]);
    expect(logs.join("\n")).toContain("WEBAUTHN_RP_NAME is still set in the environment, to the value in effect");

    // Once the app's value is another, the variable misleads: a warning.
    saveSettings(db, { backup: { keep: 30 } });
    const later = takeOverEnvironment(db, { env, log: () => {}, warn: (m) => warnings.push(m) });
    expect(later.differing).toEqual(["BACKUP_KEEP"]);
    expect(warnings).toEqual([expect.stringMatching(/^BACKUP_KEEP is set in the environment but no longer read, and the app's value is used/)]);
  });
});

describe("two processes", () => {
  let dir: string;
  beforeEach(() => {
    dir = mkdtempSync(join(tmpdir(), "ohana-settings-"));
  });
  afterEach(() => rmSync(dir, { recursive: true, force: true }));

  it("see each other's change within the check interval", () => {
    const file = join(dir, "ohana.db");
    const open = () => {
      const sqlite = new Database(file);
      sqlite.pragma("journal_mode = WAL");
      return { sqlite, db: drizzle(sqlite, { schema }) as unknown as Db };
    };
    const server = open();
    migrate(server.db as never, { migrationsFolder: "./drizzle" });
    const worker = open();
    try {
      const t = 1_000_000;
      expect(getSettings(worker.db, { now: t }).modules.disabled).toEqual([]);
      saveSettings(server.db, { modules: { disabled: ["chores"] } });
      // Within the interval the worker goes by what it has; then it looks, and sees it.
      expect(getSettings(worker.db, { now: t + SETTINGS_CHECK_MS - 1 }).modules.disabled).toEqual([]);
      expect(getSettings(worker.db, { now: t + SETTINGS_CHECK_MS }).modules.disabled).toEqual(["chores"]);
      expect(moduleEnabled("chores")).toBe(false);
      // Nothing new: the same object, nothing read again.
      const same = getSettings(worker.db, { now: t + 3 * SETTINGS_CHECK_MS });
      expect(getSettings(worker.db, { now: t + 5 * SETTINGS_CHECK_MS })).toBe(same);
    } finally {
      server.sqlite.close();
      worker.sqlite.close();
    }
  });
});

describe("in effect", () => {
  it("turns modules off and on", () => {
    expect(moduleEnabled("finance")).toBe(true);
    setSettings(db, { modules: { disabled: ["finance", "health"] } });
    expect(moduleEnabled("finance")).toBe(false);
    expect(serverInfo().modules).not.toContain("health");
    setSettings(db, { modules: { disabled: [] } });
    expect(moduleEnabled("finance")).toBe(true);
  });

  it("turns the relay and the holidays off, names the passkeys, and tunes the jobs", () => {
    setSettings(db, {
      services: { pushRelayUrl: "", holidaysUrl: "" },
      passkeys: { rpName: "Krugs" },
      advanced: { apptRunLeaseMinutes: 5, apptRequestTimeoutSeconds: 12 },
    });
    expect(pushRelayUrl()).toBeNull();
    expect(serverInfo()).toMatchObject({ push: null, holidays: false });
    expect(getRpName()).toBe("Krugs");
    expect(leaseMs()).toBe(5 * 60_000);
    expect(requestTimeoutMs()).toBe(12_000);
  });

  it("moves the notifications' hour", async () => {
    const anna = makeUser(db, { name: "Anna" });
    const familyId = makeFamily(db, anna.id).id;
    const push = fakePush(db);
    push.device(anna.id, 1);
    addPerson(db, { id: anna.id }, familyId, { name: "Mia", birthday: "2025-02-10" }, NOW);
    setSettings(db, { notifications: { notifyHour: 10 } });
    expect(await healthNotifications(db, new Date(2026, 9, 12, 9), { push: push.client })).toEqual([]);
    expect(await healthNotifications(db, new Date(2026, 9, 12, 10), { push: push.client })).toHaveLength(1);
  });

  it("sets the processes' time zone", () => {
    const before = process.env.TZ;
    try {
      manageTimeZone();
      setSettings(db, { timeZone: "Asia/Tokyo" });
      expect(process.env.TZ).toBe("Asia/Tokyo");
      expect(new Date("2026-01-01T00:00:00Z").getHours()).toBe(9);
      setSettings(db, { timeZone: "America/New_York" });
      expect(new Date("2026-01-01T12:00:00Z").getHours()).toBe(7);
    } finally {
      manageTimeZone(false);
      if (before === undefined) delete process.env.TZ;
      else process.env.TZ = before;
    }
  });

  it("starts, moves and stops the backup to S3-compatible storage", async () => {
    const dir = mkdtempSync(join(tmpdir(), "ohana-settings-backup-"));
    const media = join(dir, "media");
    mkdirSync(join(media, "recipes"), { recursive: true });
    writeFileSync(join(media, "recipes", "1.webp"), "soup");
    const mediaBefore = process.env.MEDIA_ROOT;
    process.env.MEDIA_ROOT = media;
    const s3 = new FakeS3();
    const logs: string[] = [];
    const runner = new S3BackupRunner(db, {
      backupDir: join(dir, "backups"), client: { fetch: s3.fetch, sleep: async () => undefined }, log: (m) => logs.push(m),
    });
    const tick = async () => {
      const started = runner.tick(new Date());
      await runner.idle();
      return started;
    };
    try {
      expect(await tick()).toBe(false);
      setSettings(db, { backup: { s3: S3 } });
      expect(await tick()).toBe(true);
      expect(s3.keys()).toEqual(["media/recipes/1.webp"]);
      expect(logs).toContain("to s3.test, bucket family-backup, not encrypted (no encryption key)");
      // Another prefix: another place, compared with what it holds (the fake serves the one bucket).
      setSettings(db, { backup: { s3: { prefix: "elsewhere" } } });
      s3.forget();
      expect(await tick()).toBe(true);
      expect(s3.requests.some((r) => r.method === "GET" && r.query.get("list-type") === "2")).toBe(true);
      // Half a setup is recorded, then turning it off clears the problem.
      db.update(settingsTable).set({ value: "null", updatedAt: new Date(Date.now() + 60_000) }).where(eq(settingsTable.key, "backup.s3.bucket")).run();
      getSettings(db, { force: true });
      expect(await tick()).toBe(false);
      expect(db.select().from(backupState).get()).toMatchObject({ problem: JSON.stringify({ code: "not_set_up" }) });
      setSettings(db, { backup: { s3: { endpoint: null, accessKeyId: null, secretAccessKey: "" } } });
      expect(await tick()).toBe(false);
      expect(logs.at(-1)).toBe("turned off");
      expect(db.select().from(backupState).get()).toMatchObject({ problem: null, error: null });
    } finally {
      await runner.stop(1000);
      if (mediaBefore === undefined) delete process.env.MEDIA_ROOT;
      else process.env.MEDIA_ROOT = mediaBefore;
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

describe("the admin API", () => {
  function setup(s3 = new FakeS3()) {
    const admin = makeUser(db, { email: "admin@test", isAdmin: true });
    const anna = makeUser(db, { email: "anna@test" });
    const family = makeFamily(db, anna.id);
    const call =
      (token: string) =>
      async (method: string, path: string, body?: unknown): Promise<Res> => {
        const res = await handleAdminApp(
          db,
          new Request(`http://ohana.test/api/v1/admin/${path}`, {
            method,
            headers: { authorization: `Bearer ${token}`, ...(body !== undefined ? { "content-type": "application/json" } : {}) },
            body: body !== undefined ? JSON.stringify(body) : undefined,
          }),
          path.split("/").filter(Boolean),
          NOW,
          { s3Client: { fetch: s3.fetch, sleep: async () => undefined } },
        );
        const text = await res.text();
        return { status: res.status, data: text ? JSON.parse(text) : null };
      };
    const tokenOf = (userId: string, familyId?: string) => createToken(db, { userId, kind: "api", familyId }, NOW).token;
    return {
      s3,
      asAdmin: call(tokenOf(admin.id)),
      asAnna: call(tokenOf(anna.id)),
      asAgent: call(tokenOf(admin.id, family.id)),
    };
  }

  it("is for administrators only, never for agent tokens", async () => {
    const s = setup();
    for (const [method, path] of [["GET", "settings"], ["PATCH", "settings"], ["POST", "settings/backup/test"], ["GET", "backup"]]) {
      expect((await s.asAnna(method, path, method === "GET" ? undefined : {})).status).toBe(404);
      expect((await s.asAgent(method, path, method === "GET" ? undefined : {})).status).toBe(403);
    }
  });

  it("answers the settings and their defaults, never a secret", async () => {
    const s = setup();
    const key = randomBytes(32).toString("base64");
    const { data, status } = await s.asAdmin("GET", "settings");
    expect(status).toBe(200);
    expect(data.defaults).toEqual(data.settings);
    expect(data.settings.backup.s3).toEqual({
      endpoint: null, bucket: null, region: "us-east-1", prefix: "", pathStyle: true, accessKeyId: null,
      hasSecretAccessKey: false, hasEncryptionKey: false, encryptionKeyId: null,
    });
    const patched = await s.asAdmin("PATCH", "settings", {
      backup: { keep: 10, s3: { ...S3, encryptionKey: key } },
      modules: { disabled: ["finance"] },
      advanced: { assistantMaxConcurrent: 2 },
    });
    expect(patched.status).toBe(200);
    expect(patched.data.settings.backup).toEqual({
      keep: 10, hour: 3,
      s3: {
        endpoint: "https://s3.test", bucket: "family-backup", region: "eu-test-1", prefix: "ohana", pathStyle: true, accessKeyId: "TESTID",
        hasSecretAccessKey: true, hasEncryptionKey: true, encryptionKeyId: keyId(Buffer.from(key, "base64")),
      },
    });
    expect(patched.data.settings.modules.disabled).toEqual(["finance"]);
    const read = await s.asAdmin("GET", "settings");
    expect(read.data.settings).toEqual(patched.data.settings);
    for (const answer of [patched, read]) {
      expect(JSON.stringify(answer.data)).not.toContain("test-only");
      expect(JSON.stringify(answer.data)).not.toContain(key);
    }
    expect(serverSettings().advanced.assistantMaxConcurrent).toBe(2);
  });

  it("says which fields are wrong, and asks before the encryption key changes", async () => {
    const s = setup();
    const bad = await s.asAdmin("PATCH", "settings", { backup: { hour: 24 }, services: { holidaysUrl: "nope" } });
    expect(bad.status).toBe(400);
    expect(bad.data.fields).toEqual({ "backup.hour": "must be between 0 and 23", "services.holidaysUrl": expect.any(String) });
    expect(bad.data.error).toContain("backup.hour: must be between 0 and 23");
    expect(getSettings(db, { force: true }).backup.hour).toBe(3);

    await s.asAdmin("PATCH", "settings", { backup: { s3: { ...S3, encryptionKey: randomBytes(32).toString("base64") } } });
    const other = randomBytes(32).toString("base64");
    const refused = await s.asAdmin("PATCH", "settings", { backup: { s3: { encryptionKey: other } } });
    expect(refused.status).toBe(409);
    expect(refused.data.error).toMatch(/new backup folder/);
    const done = await s.asAdmin("PATCH", "settings", { backup: { s3: { encryptionKey: other } }, confirmEncryptionKeyChange: true });
    expect(done.data.settings.backup.s3.encryptionKeyId).toBe(keyId(Buffer.from(other, "base64")));
    // Blank secret: removed (with the rest of the storage).
    const off = await s.asAdmin("PATCH", "settings", {
      backup: { s3: { endpoint: null, bucket: null, accessKeyId: null, secretAccessKey: "", encryptionKey: null } }, confirmEncryptionKeyChange: true,
    });
    expect(off.data.settings.backup.s3).toMatchObject({ endpoint: null, hasSecretAccessKey: false, hasEncryptionKey: false });
  });

  it("tests the connection with the unsaved settings, the stored secret filling in", async () => {
    const s = setup();
    expect((await s.asAdmin("POST", "settings/backup/test", {})).status).toBe(400);
    expect(await s.asAdmin("POST", "settings/backup/test", { backup: { s3: S3 } })).toEqual({ status: 200, data: { ok: true, problem: null } });
    // It cleaned up after itself.
    expect(s.s3.keys()).toEqual([]);
    expect(s.s3.requests.map((r) => r.method)).toEqual(["PUT", "GET", "GET", "DELETE"]);
    // Nothing was saved.
    expect(getSettings(db, { force: true }).backup.s3.endpoint).toBeNull();

    await s.asAdmin("PATCH", "settings", { backup: { s3: S3 } });
    expect((await s.asAdmin("POST", "settings/backup/test", { backup: { s3: { prefix: "other", secretAccessKey: "" } } })).data).toEqual({ ok: true, problem: null });
    // A wrong secret: the fake bucket refuses the signature.
    expect((await s.asAdmin("POST", "settings/backup/test", { backup: { s3: { secretAccessKey: "wrong" } } })).data)
      .toEqual({ ok: false, problem: { code: "key_refused" } });
    expect((await s.asAdmin("POST", "settings/backup/test", { backup: { s3: { bucket: "another" } } })).data)
      .toEqual({ ok: false, problem: { code: "no_bucket" } });
    s.s3.intercept = () => new Response("", { status: 301, headers: { "x-amz-bucket-region": "eu-west-1" } });
    expect((await s.asAdmin("POST", "settings/backup/test")).data).toEqual({ ok: false, problem: { code: "wrong_region", region: "eu-west-1" } });
    s.s3.intercept = () => s3Error(403, "AccessDenied");
    expect((await s.asAdmin("POST", "settings/backup/test")).data).toEqual({ ok: false, problem: { code: "refused", status: 403 } });
    s.s3.intercept = () => new Error("offline");
    expect((await s.asAdmin("POST", "settings/backup/test")).data).toEqual({ ok: false, problem: { code: "unreachable" } });
    const answers = JSON.stringify(s.s3.requests);
    expect(answers).not.toContain("test-only");
  });

  it("answers the backup's state", async () => {
    const s = setup();
    expect((await s.asAdmin("GET", "backup")).data).toEqual({
      configured: false, lastAt: null, databaseAt: null, pending: 0, error: null, problem: null,
    });
    await s.asAdmin("PATCH", "settings", { backup: { s3: S3 } });
    db.insert(backupState).values({ id: 1, lastAt: NOW, pending: 2, updatedAt: NOW }).run();
    expect((await s.asAdmin("GET", "backup")).data).toMatchObject({ configured: true, lastAt: NOW.toISOString(), pending: 2 });
  });
});
