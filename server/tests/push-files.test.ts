// Phase 14, changed files told to the app's File Provider extensions: the routes under
// /api/v1/me/push/files and the worker's FilesPushRunner (gathering, who is told, trying again).
// The relay is a fake; nothing touches the network.

import { eq } from "drizzle-orm";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { handleAccountApp } from "@/lib/auth/app-routes";
import { createToken, deleteToken } from "@/lib/auth/tokens";
import type { Db } from "@/lib/db";
import { familyMembers, kbFilesState, pushDevices, pushFileDevices, pushFileDomains } from "@/lib/db/schema";
import { DEFAULT_PUSH_RELAY_URL } from "@/lib/push/config";
import { registerFileDevice } from "@/lib/push/file-devices";
import { FilesPushRunner, MAX_RETRY_MS, MAX_WAIT_MS, QUIET_MS, RETRY_MS } from "@/lib/push/files";
import { fetchRelay, type RelayFilesClient, type RelayFilesMessage, type RelayResult } from "@/lib/push/relay";
import { createTestDb } from "@/lib/test/db";
import { NOW, makeFamily, makeHousehold } from "@/lib/test/factories";
import { overrideSettings } from "@/lib/settings/current";
import { resetSettings } from "@/lib/settings/store";

afterEach(() => {
  resetSettings();
  vi.unstubAllGlobals();
});

let db: Db;
let editorId: string;
let viewerId: string;
let outsiderId: string;
let familyId: string;

beforeEach(() => {
  vi.spyOn(console, "warn").mockImplementation(() => undefined);
  db = createTestDb();
  ({ editorId, viewerId, outsiderId, familyId } = makeHousehold(db));
});

const devices = () => db.select().from(pushFileDevices).all();
const domains = () => db.select().from(pushFileDomains).all();

describe("the routes", () => {
  let device: { token: string; row: { id: string } };
  const call = async (method: string, body?: unknown, token = device.token) => {
    const res = await handleAccountApp(
      db,
      new Request("http://ohana.test/api/v1/me/push/files", {
        method,
        headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
        body: body !== undefined ? JSON.stringify(body) : undefined,
      }),
      ["push", "files"],
      NOW,
    );
    return { status: res.status, data: (await res.json()) as any };
  };

  beforeEach(() => {
    device = createToken(db, { userId: viewerId, kind: "api", name: "Mac (app)" }, NOW);
  });

  it("registers the calling device, sealed, with the domains of the account's families", async () => {
    const other = makeFamily(db, outsiderId).id;
    const put = await call("PUT", { relayToken: "r1.abc_DEF-1", domains: { [familyId]: "dom-1", [other]: "dom-2", nope: "dom-3" } });
    expect(put).toEqual({ status: 200, data: { registered: true, domains: { [familyId]: "dom-1" } } });
    expect(devices()).toMatchObject([{ tokenId: device.row.id, userId: viewerId, lastError: null }]);
    expect(devices()[0].relayToken).not.toContain("r1.");

    // Renewing replaces the domains, and keeps one registration.
    const own = makeFamily(db, viewerId).id;
    const again = await call("PUT", { relayToken: "r1.new", domains: { [own]: "dom-4" } });
    expect(again.data).toEqual({ registered: true, domains: { [own]: "dom-4" } });
    expect(devices()).toHaveLength(1);
    expect(domains()).toHaveLength(1);

    expect(await call("DELETE")).toEqual({ status: 200, data: { registered: false, domains: {} } });
    expect(devices()).toHaveLength(0);
    expect(domains()).toHaveLength(0);
  });

  it("keeps how far a domain was told, unless it is another one", async () => {
    await call("PUT", { relayToken: "r1.a", domains: { [familyId]: "dom-1" } });
    db.update(pushFileDomains).set({ pushed: "e.7" }).run();
    await call("PUT", { relayToken: "r1.b", domains: { [familyId]: "dom-1" } });
    expect(domains()[0].pushed).toBe("e.7");
    await call("PUT", { relayToken: "r1.b", domains: { [familyId]: "dom-2" } });
    expect(domains()[0].pushed).toBe("");
  });

  it("refuses bad input, and answers 404 when push is off", async () => {
    for (const body of [
      {},
      { relayToken: "r1.a" },
      { relayToken: "apns", domains: {} },
      { relayToken: "r1.a", domains: { [familyId]: "" } },
      { relayToken: "r1.a", domains: { [familyId]: "a b" } },
      { relayToken: "r1.a", domains: { [familyId]: "x".repeat(65) } },
      { relayToken: "r1.a", domains: [] },
    ]) {
      expect((await call("PUT", body)).status, JSON.stringify(body)).toBe(400);
    }
    expect((await call("PUT", { relayToken: "r1.a", domains: {} }, "nope")).status).toBe(401);
    overrideSettings({ services: { pushRelayUrl: "" } });
    expect((await call("PUT", { relayToken: "r1.a", domains: {} })).status).toBe(404);
  });

  it("goes with the API token, apart from the notifications", async () => {
    await call("PUT", { relayToken: "r1.a", domains: { [familyId]: "dom-1" } });
    expect(db.select().from(pushDevices).all()).toHaveLength(0);
    deleteToken(db, device.row.id);
    expect(devices()).toHaveLength(0);
    expect(domains()).toHaveLength(0);
  });
});

describe("FilesPushRunner", () => {
  let answer: (m: RelayFilesMessage) => RelayResult;
  let sent: { url: string; messages: RelayFilesMessage[] }[];
  let runner: FilesPushRunner;
  let at: number;
  const relay: RelayFilesClient = {
    async sendFiles(url, messages) {
      sent.push({ url, messages });
      return messages.map(answer);
    },
  };

  /** Raises (or sets) the family's change counter, as every write to its files does. */
  const change = (n: number, family = familyId, epoch = "e") => {
    const set = { change: n, epoch };
    db.insert(kbFilesState)
      .values({ familyId: family, ...set })
      .onConflictDoUpdate({ target: kbFilesState.familyId, set })
      .run();
  };
  const addDevice = (userId: string, n: number, map: Record<string, string> = { [familyId]: `dom-${n}` }) => {
    const { row } = createToken(db, { userId, kind: "api", name: `Device ${n}` }, NOW);
    registerFileDevice(db, { id: userId }, row.id, { relayToken: `r1.${n}`, domains: map }, NOW);
    return row.id;
  };
  /** `ms` later, one tick and the round it started. */
  const after = async (ms: number) => {
    at += ms;
    const started = runner.tick(new Date(at));
    await runner.idle();
    return started;
  };
  const told = () => sent.flatMap((s) => s.messages.map((m) => m.domain));

  beforeEach(() => {
    answer = () => ({ status: "ok" });
    sent = [];
    at = NOW.getTime();
    runner = new FilesPushRunner(db, { relay });
  });

  it("tells every member's device, with nothing but its domain, once the family is at rest", async () => {
    addDevice(editorId, 1);
    addDevice(viewerId, 2);
    addDevice(outsiderId, 3); // not a member: registered without the family
    change(4);
    expect(await after(0)).toBe(false);
    change(5);
    expect(await after(QUIET_MS - 1)).toBe(false);
    expect(await after(QUIET_MS - 1)).toBe(false);
    expect(await after(1)).toBe(true);
    expect(sent).toEqual([
      {
        url: DEFAULT_PUSH_RELAY_URL,
        messages: expect.arrayContaining([
          { relayToken: "r1.1", domain: "dom-1" },
          { relayToken: "r1.2", domain: "dom-2" },
        ]),
      },
    ]);
    expect(sent[0].messages).toHaveLength(2);
    expect(domains().map((d) => d.pushed)).toEqual(["e.5", "e.5"]);
    expect(devices().filter((d) => d.lastSentAt)).toHaveLength(2);
    // Told once.
    await after(QUIET_MS);
    expect(await after(QUIET_MS)).toBe(false);
    expect(sent).toHaveLength(1);
  });

  it("doesn't wait longer than MAX_WAIT_MS while changes keep coming", async () => {
    addDevice(editorId, 1);
    let n = 0;
    for (let ms = 0; ms < MAX_WAIT_MS; ms += 1000) {
      change(++n);
      expect(await after(ms === 0 ? 0 : 1000)).toBe(false);
    }
    change(++n);
    expect(await after(1000)).toBe(true);
    expect(domains()[0].pushed).toBe(`e.${n}`);
  });

  it("tells each family's domain only of its own changes", async () => {
    const second = makeFamily(db, editorId).id;
    addDevice(editorId, 1, { [familyId]: "dom-a", [second]: "dom-b" });
    change(1);
    change(1, second);
    await after(0);
    await after(QUIET_MS);
    expect(told().sort()).toEqual(["dom-a", "dom-b"]);
    change(2, second);
    await after(0);
    await after(QUIET_MS);
    expect(told().slice(2)).toEqual(["dom-b"]);
  });

  it("no longer tells someone who left the family", async () => {
    addDevice(viewerId, 2);
    db.delete(familyMembers).where(eq(familyMembers.userId, viewerId)).run();
    change(1);
    await after(0);
    expect(await after(QUIET_MS)).toBe(false);
  });

  it("forgets gone and unknown devices", async () => {
    addDevice(editorId, 1);
    addDevice(editorId, 2);
    addDevice(viewerId, 3);
    answer = (m) => ({ status: m.relayToken === "r1.1" ? "gone" : m.relayToken === "r1.2" ? "invalid" : "ok" });
    change(1);
    await after(0);
    await after(QUIET_MS);
    expect(devices().map((d) => d.userId)).toEqual([viewerId]);
    expect(domains().map((d) => d.domainId)).toEqual(["dom-3"]);
  });

  it("tries a device it couldn't tell again, later each time, with the newest state", async () => {
    addDevice(editorId, 1);
    addDevice(viewerId, 2);
    answer = (m) => ({ status: m.relayToken === "r1.1" ? "error" : "ok" });
    change(1);
    await after(0);
    await after(QUIET_MS);
    expect(told().sort()).toEqual(["dom-1", "dom-2"]);
    expect(devices().find((d) => d.userId === editorId)?.lastError).toBe("error");

    // Meanwhile another change: only the other device hears of it.
    change(2);
    await after(1000);
    await after(QUIET_MS);
    expect(told().slice(2)).toEqual(["dom-2"]);

    await after(RETRY_MS);
    await after(QUIET_MS);
    expect(told().slice(3)).toEqual(["dom-1"]);
    // The second failure waits twice as long.
    await after(RETRY_MS);
    expect(await after(QUIET_MS)).toBe(false);
    answer = () => ({ status: "ok" });
    await after(RETRY_MS);
    await after(QUIET_MS);
    expect(told().slice(4)).toEqual(["dom-1"]);
    expect(domains().map((d) => d.pushed)).toEqual(["e.2", "e.2"]);
    expect(devices().every((d) => d.lastError === null)).toBe(true);
  });

  it("waits as long as the relay says, unless the device registers again", async () => {
    const tokenId = addDevice(editorId, 1);
    answer = () => ({ status: "limited", retryAfter: 600 });
    change(1);
    await after(0);
    await after(QUIET_MS);
    await after(500_000);
    expect(await after(QUIET_MS)).toBe(false);
    answer = () => ({ status: "ok" });
    registerFileDevice(db, { id: editorId }, tokenId, { relayToken: "r1.9", domains: { [familyId]: "dom-1" } }, NOW);
    await after(0);
    expect(await after(QUIET_MS)).toBe(true);
    expect(sent[1].messages).toEqual([{ relayToken: "r1.9", domain: "dom-1" }]);
  });

  it("keeps a device that registered again while the relay said the old token is gone", async () => {
    const tokenId = addDevice(editorId, 1);
    answer = () => {
      registerFileDevice(db, { id: editorId }, tokenId, { relayToken: "r1.9", domains: { [familyId]: "dom-1" } }, NOW);
      return { status: "gone" };
    };
    change(1);
    await after(0);
    await after(QUIET_MS);
    expect(devices()).toHaveLength(1);
    expect(domains()[0].pushed).toBe("");
  });

  it("another epoch (a restored backup) is a change too", async () => {
    addDevice(editorId, 1);
    change(9);
    await after(0);
    await after(QUIET_MS);
    change(9, familyId, "f");
    await after(0);
    expect(await after(QUIET_MS)).toBe(true);
    expect(domains()[0].pushed).toBe("f.9");
  });

  it("a relay that throws is a failure like another", async () => {
    addDevice(editorId, 1);
    runner = new FilesPushRunner(db, { relay: { sendFiles: () => Promise.reject(new Error("down")) } });
    change(1);
    await after(0);
    expect(await after(QUIET_MS)).toBe(true);
    expect(devices()[0].lastError).toBe("error");
    expect(domains()[0].pushed).toBe("");
  });

  it("asks a relay that doesn't take file pushes again only after an hour, saying so once", async () => {
    addDevice(editorId, 1);
    addDevice(viewerId, 2);
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    vi.spyOn(console, "info").mockImplementation(() => {});
    answer = () => ({ status: "unsupported" });
    change(1);
    await after(0);
    expect(await after(QUIET_MS)).toBe(true);
    expect(domains().map((d) => d.pushed)).toEqual(["", ""]);
    expect(devices()).toHaveLength(2);
    expect(warn).toHaveBeenCalledTimes(1);
    expect(String(warn.mock.calls[0][0])).toContain("doesn't take file pushes");

    change(2);
    expect(await after(MAX_RETRY_MS - 1)).toBe(false);
    expect(sent).toHaveLength(1);
    await after(1);
    expect(await after(QUIET_MS)).toBe(true);
    expect(warn).toHaveBeenCalledTimes(1);

    answer = () => ({ status: "ok" });
    await after(MAX_RETRY_MS);
    expect(await after(QUIET_MS)).toBe(true);
    expect(domains().map((d) => d.pushed)).toEqual(["e.2", "e.2"]);
    expect(sent).toHaveLength(3);
    warn.mockRestore();
  });

  it("does nothing with push or the module off, or once stopped", async () => {
    addDevice(editorId, 1);
    change(1);
    overrideSettings({ services: { pushRelayUrl: "" } });
    await after(0);
    expect(await after(QUIET_MS)).toBe(false);
    resetSettings();
    overrideSettings({ modules: { disabled: ["knowledge"] } });
    await after(0);
    expect(await after(QUIET_MS)).toBe(false);
    resetSettings();
    await after(0);
    await runner.stop(100);
    expect(await after(QUIET_MS)).toBe(false);
    expect(sent).toHaveLength(0);
  });
});

describe("the relay client", () => {
  it("takes a 400 to file pushes as a relay that doesn't know them, not to alerts", async () => {
    vi.stubGlobal("fetch", vi.fn(async () => Response.json({ error: "Expected {messages: [{relayToken, payload}]}" }, { status: 400 })));
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    const files = [{ relayToken: "r1.a", domain: "dom-1" }, { relayToken: "r1.b", domain: "dom-2" }];
    expect(await fetchRelay.sendFiles("https://push.example", files)).toEqual([
      { status: "unsupported" },
      { status: "unsupported" },
    ]);
    expect(warn).not.toHaveBeenCalled();
    expect(await fetchRelay.send("https://push.example", [{ relayToken: "r1.a", payload: "AAAA" }])).toEqual([
      { status: "error" },
    ]);
    warn.mockRestore();
  });

  it("posts {relayToken, domain}", async () => {
    const fetchMock = vi.fn(async () => Response.json({ results: [{ status: "limited", retryAfter: 5 }] }));
    vi.stubGlobal("fetch", fetchMock);
    const message = { relayToken: "r1.a", domain: "dom-1" };
    expect(await fetchRelay.sendFiles("https://push.example", [message])).toEqual([{ status: "limited", retryAfter: 5 }]);
    const [url, init] = fetchMock.mock.calls[0] as unknown as [string, RequestInit];
    expect(url).toBe("https://push.example/v1/send");
    expect(JSON.parse(String(init.body))).toEqual({ messages: [message] });
  });
});
