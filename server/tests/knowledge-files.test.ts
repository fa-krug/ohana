// The family's files on the server (/families/{id}/knowledge/files…, lib/knowledge/files/): who
// may do what, uploads as streams (limit, hash, names), downloads with ranges, the tree (moving,
// renaming, case), what changed since an anchor, the trash and its end, earlier versions, and the
// documents that follow the files (an existing one taken over, unread ones, older apps).

import { randomBytes } from "node:crypto";
import { existsSync, mkdirSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { open } from "node:fs/promises";
import { join } from "node:path";
import Database from "better-sqlite3";
import { eq } from "drizzle-orm";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { Db } from "@/lib/db";
import { aiSettings, backupState, kbChunks, kbDocuments, kbFilesState, kbNodes, kbNodeTombstones, kbVersions } from "@/lib/db/schema";
import { deleteFamily } from "@/lib/families/manage";
import { collectBlobs, receive, sweepFiles } from "@/lib/knowledge/files/blobs";
import { renewFilesEpochs } from "@/lib/knowledge/files/changes";
import { contentDisposition, parseRange } from "@/lib/knowledge/files/content";
import { freeName, nameKey } from "@/lib/knowledge/files/names";
import { addFile } from "@/lib/knowledge/files/store";
import { KnowledgeRunner } from "@/lib/knowledge/runner";
import { searchKnowledge } from "@/lib/knowledge/search";
import { chunkSources } from "@/lib/knowledge/sources";
import { cleanup } from "@/lib/maintenance/cleanup";
import { applyMigrations, createTestDb } from "@/lib/test/db";
import { NOW, makeFamily, makeUser } from "@/lib/test/factories";
import { filesCaller, filesOnDisk, mediaFolder, sha } from "@/lib/test/files";
import { overrideSettings } from "@/lib/settings/current";
import { resetSettings } from "@/lib/settings/store";

const DAY = 24 * 60 * 60 * 1000;
const F = "/knowledge/files";

let db: Db;
let media: ReturnType<typeof mediaFolder>;
let editorId: string;
let viewerId: string;
let familyId: string;
let now: Date;
let edit: ReturnType<typeof filesCaller>;
let view: ReturnType<typeof filesCaller>;

beforeEach(() => {
  db = createTestDb();
  media = mediaFolder();
  now = NOW;
  editorId = makeUser(db, { name: "Anna" }).id;
  viewerId = makeUser(db, { name: "Ben" }).id;
  familyId = makeFamily(db, editorId, [{ userId: viewerId, role: "viewer" }]).id;
  edit = filesCaller(db, familyId, editorId, () => now);
  view = filesCaller(db, familyId, viewerId, () => now);
});

afterEach(() => {
  media.clean();
  resetSettings();
});

const later = (ms: number) => (now = new Date(now.getTime() + ms));
const query = (params: Record<string, string | number>) => new URLSearchParams(Object.entries(params).map(([k, v]) => [k, String(v)])).toString();

async function upload(name: string, content: string | Buffer = name, params: Record<string, string | number> = {}) {
  const res = await edit("PUT", `${F}/upload?${query({ name, hash: sha(content), ...params })}`, content);
  return { ...res, item: res.data.item };
}
const folder = async (name: string, parentId = "root") => (await edit("POST", `${F}/folders`, { parentId, name })).data.item;
const item = async (id: string) => (await edit("GET", `${F}/items/${id}`)).data.item;
const names = (res: { data: { items: { name: string }[] } }) => res.data.items.map((i) => i.name);
const children = async (id = "root", call = edit) => names(await call("GET", `${F}/items/${id}/children`));
const doc = (nodeId: string) => db.select().from(kbDocuments).where(eq(kbDocuments.nodeId, nodeId)).get()!;
const disk = () => filesOnDisk(media.dir, familyId);

/** The worker reads what waits for it. */
async function index() {
  const runner = new KnowledgeRunner(db, { now: () => now, log: () => {} });
  runner.tick();
  await vi.waitFor(() => expect(runner.active).toBe(0));
  await runner.stop(100);
}

const putText = (id: string, hash: string, pages: string[], extra: object = {}) => edit("PUT", `${F}/items/${id}/text`, { hash, reader: 2, pages, ...extra });

/** A file with its text read and indexed. */
async function readFile(name: string, text: string, params: Record<string, string | number> = {}) {
  const { item: i } = await upload(name, name + text, params);
  await putText(i.id, i.hash, [text]);
  await index();
  return i;
}

describe("files: access", () => {
  it("members read, editors change, nobody else finds the family", async () => {
    const { item: a } = await upload("a.txt", "hello");
    const stranger = filesCaller(db, familyId, makeUser(db, { name: "Eve" }).id);
    for (const path of [`/items/root`, `/items/root/children`, `/anchor`, `/trash`, `/unread`, `/items/${a.id}`, `/items/${a.id}/versions`, `/lookup?hash=${a.hash}`]) {
      expect([path, (await view("GET", F + path)).status]).toEqual([path, 200]);
      expect([path, (await stranger("GET", F + path)).status]).toEqual([path, 404]);
    }
    expect((await view("GET", `${F}/items/${a.id}/content`)).bytes.toString()).toBe("hello");
    expect((await stranger("GET", `${F}/items/${a.id}/content`)).status).toBe(404);
    const writes: [string, string, unknown?][] = [
      ["POST", "/folders", { parentId: "root", name: "x" }],
      ["PUT", "/upload?name=x.txt", "x"],
      ["POST", "/folder-moved", { folderId: "x" }],
      ["PUT", `/items/${a.id}/content?base=${a.hash}`, "x"],
      ["PUT", `/items/${a.id}/text`, { hash: a.hash, reader: 1, pages: [] }],
      ["PATCH", `/items/${a.id}`, { name: "b.txt" }],
      ["POST", `/items/${a.id}/trash`],
      ["POST", `/items/${a.id}/restore`],
      ["DELETE", `/items/${a.id}`],
      ["POST", `/items/${a.id}/versions/${a.hash}/restore`],
    ];
    for (const [method, path, body] of writes) {
      expect([path, (await view(method, F + path, body)).status]).toEqual([path, 403]);
      expect([path, (await stranger(method, F + path, body)).status]).toEqual([path, 404]);
    }
    expect((await view("GET", `${F}/items/${a.id}`)).data.item.canEdit).toBe(false);
    expect(await children()).toEqual(["a.txt"]);
  });

  it("another family's files are not found, by their editor's hand either", async () => {
    const other = makeFamily(db, editorId).id;
    const { item: a } = await upload("a.txt", "hello");
    const elsewhere = filesCaller(db, other, editorId);
    expect((await elsewhere("GET", `${F}/items/${a.id}`)).status).toBe(404);
    expect((await elsewhere("GET", `${F}/lookup?hash=${a.hash}`)).status).toBe(404);
    expect((await elsewhere("PUT", `${F}/upload?name=x&parentId=${a.parentId}`, "x")).status).toBe(404);
    expect((await elsewhere("POST", `${F}/items/${a.id}/trash`)).status).toBe(404);
    const own = (await elsewhere("PUT", `${F}/upload?name=own.txt`, "own")).data.item;
    expect((await elsewhere("PATCH", `${F}/items/${own.id}`, { parentId: a.parentId })).status).toBe(404);
  });

  it("answers 404 with the module off, 404 and 405 for what isn't there", async () => {
    expect((await edit("GET", `${F}/nope`)).status).toBe(404);
    expect((await edit("GET", `${F}/items`)).status).toBe(404);
    expect((await edit("GET", `${F}/items/root/nope`)).status).toBe(404);
    expect((await edit("GET", `${F}/items/root/children/more`)).status).toBe(404);
    expect((await edit("POST", `${F}/anchor`)).status).toBe(405);
    expect((await edit("DELETE", `${F}/items/root/children`)).status).toBe(405);
    overrideSettings({ modules: { disabled: ["knowledge"] } });
    expect((await edit("GET", `${F}/items/root`)).status).toBe(404);
  });
});

describe("files: uploading", () => {
  it("stores the bytes by their hash and makes an item", async () => {
    const content = randomBytes(300_000);
    const res = await upload("Police.pdf", content, { mtime: 1_700_000_000_123, tags: JSON.stringify(["Auto", " Auto "]) });
    const root = await item("root");
    expect(res.status).toBe(201);
    expect(res.data).toEqual({
      duplicate: false,
      item: {
        id: expect.any(String),
        parentId: root.id,
        kind: "file",
        name: "Police.pdf",
        path: "Police.pdf",
        hash: sha(content),
        size: 300_000,
        mtime: 1_700_000_000_123,
        createdAt: NOW.toISOString(),
        tags: ["Auto"],
        trashed: false,
        trashedAt: null,
        trashedWith: null,
        isNew: false,
        documentId: expect.any(String),
        excluded: false,
        canEdit: true,
        version: expect.any(String),
      },
    });
    expect(root).toMatchObject({ parentId: null, kind: "folder", name: "", path: "", hash: null, documentId: null });
    expect(disk()).toEqual({ blobs: [sha(content)], temps: 0 });
    expect((await edit("GET", `${F}/items/${res.item.id}/content`)).bytes.equals(content)).toBe(true);
  });

  it("refuses other bytes than the hash says and leaves nothing behind", async () => {
    const res = await edit("PUT", `${F}/upload?name=a.txt&hash=${sha("other")}`, "hello");
    expect(res).toMatchObject({ status: 422, data: { error: "The bytes don't have this hash" } });
    expect(disk()).toEqual({ blobs: [], temps: 0 });
    expect(await children()).toEqual([]);
  });

  it("stops a stream at the limit and when it breaks off, without reading it all", async () => {
    let sent = 0;
    const source = async function* (chunks: number, fail = false) {
      for (let i = 0; i < chunks; i++) {
        sent++;
        yield new Uint8Array(1000);
      }
      if (fail) throw new Error("gone");
    };
    await expect(receive(familyId, source(100), 5000)).rejects.toMatchObject({ status: 413 });
    expect(sent).toBe(6);
    await expect(receive(familyId, source(3, true))).rejects.toThrow("gone");
    expect(disk()).toEqual({ blobs: [], temps: 0 });
    expect(await receive(familyId, source(5), 5000)).toMatchObject({ size: 5000 });
    // A length that says so is refused before a byte comes.
    const res = await edit("PUT", `${F}/upload?name=a.bin`, "x", { "content-length": String(200 * 1024 * 1024) });
    expect(res.status).toBe(413);
  });

  it("says so when the disk is full, and leaves nothing behind", async () => {
    const { item: a } = await upload("a.txt", "a");
    const probe = await open(join(media.dir, "probe"), "w");
    const handles = Object.getPrototypeOf(probe);
    await probe.close();
    const log = vi.spyOn(console, "error").mockImplementation(() => {});
    for (const code of ["ENOSPC", "EDQUOT"]) {
      const full = vi.spyOn(handles, "writeFile").mockRejectedValue(Object.assign(new Error("no space left on device"), { code }));
      const res = await edit("PUT", `${F}/upload?name=b.txt`, "b");
      expect(res).toMatchObject({ status: 507, data: { error: "The server's disk is full: the file couldn't be stored" } });
      expect((await edit("PUT", `${F}/items/${a.id}/content?base=${a.hash}`, "b")).status).toBe(507);
      full.mockRestore();
    }
    log.mockRestore();
    expect(disk()).toEqual({ blobs: [a.hash], temps: 0 });
    expect(await item(a.id)).toEqual(a);
    expect((await upload("b.txt", "b")).status).toBe(201);
  });

  it("takes a body that arrives in pieces, and an empty one", async () => {
    const stream = new ReadableStream<Uint8Array>({
      start(c) {
        for (const part of ["one ", "two ", "three"]) c.enqueue(new TextEncoder().encode(part));
        c.close();
      },
    });
    const res = await edit("PUT", `${F}/upload?name=a.txt`, stream);
    expect(res.data.item).toMatchObject({ hash: sha("one two three"), size: 13 });
    const broken = new ReadableStream<Uint8Array>({
      start(c) {
        c.enqueue(new Uint8Array(10));
        c.error(new Error("the client went away"));
      },
    });
    vi.spyOn(console, "error").mockImplementationOnce(() => {});
    expect((await edit("PUT", `${F}/upload?name=b.txt`, broken)).status).toBeGreaterThanOrEqual(400);
    expect(disk().temps).toBe(0);
    const empty = await edit("PUT", `${F}/upload?name=empty.txt`);
    expect(empty.data.item).toMatchObject({ size: 0, hash: sha("") });
    expect((await edit("GET", `${F}/items/${empty.data.item.id}/content`)).bytes.length).toBe(0);
  });

  it("takes names as they are, but none that leaves its folder or hides", async () => {
    for (const name of ["../x", "a/b", "..", ".", ".hidden", "", "  ", "a\u0000b", "a\\b", "x".repeat(256)]) {
      expect([name, (await edit("PUT", `${F}/upload?${query({ name })}`, "x")).status]).toEqual([name, 400]);
      expect([name, (await edit("POST", `${F}/folders`, { parentId: "root", name })).status]).toEqual([name, 400]);
    }
    for (const path of ["../x", "a/../../x", "a/.git", "a//b"]) {
      expect([path, (await edit("PUT", `${F}/upload?${query({ name: "x", folder: path })}`, "x")).status]).toEqual([path, 400]);
    }
    expect((await edit("PUT", `${F}/upload?name=x&tags=nope`, "x")).status).toBe(400);
    expect((await edit("PUT", `${F}/upload?name=x&mtime=1.5`, "x")).status).toBe(400);
    expect((await edit("PUT", `${F}/upload?name=x&source=mail`, "x")).status).toBe(400);
    expect((await edit("PUT", `${F}/upload?name=x&hash=nope`, "x")).status).toBe(400);
    expect((await edit("PUT", `${F}/upload?name=x&parentId=nope`, "x")).status).toBe(404);
    expect(await children()).toEqual([]);
    // NFC, whatever comes.
    expect((await upload("Kündigung.pdf".normalize("NFD"))).item.name).toBe("Kündigung.pdf".normalize("NFC"));
  });

  it("makes the folders below the parent, reusing them whatever their case", async () => {
    const a = await upload("a.txt", "a", { folder: "Versicherungen/Auto" });
    const b = await upload("b.txt", "b", { folder: "/versicherungen/AUTO/" });
    expect(a.item.path).toBe("Versicherungen/Auto/a.txt");
    expect(b.item.path).toBe("Versicherungen/Auto/b.txt");
    expect(b.item.parentId).toBe(a.item.parentId);
    const clash = await upload("c.txt", "c", { folder: "Versicherungen/Auto/a.txt" });
    expect(clash).toMatchObject({ status: 409, data: { item: { id: a.item.id } } });
  });

  it("refuses a taken name with the file that has it, or numbers it", async () => {
    const a = await upload("Scan.pdf", "1");
    const clash = await upload("SCAN.PDF", "2");
    expect(clash.status).toBe(409);
    expect(clash.data).toEqual({ error: "“Scan.pdf” already exists here", item: a.item });
    expect(disk()).toEqual({ blobs: [sha("1")], temps: 0 });
    expect((await upload("SCAN.PDF", "2", { rename: 1 })).item.name).toBe("SCAN 2.PDF");
    expect((await upload("scan.pdf", "3", { rename: 1 })).item.name).toBe("scan 3.pdf");
    const dir = await folder("Scans");
    expect(await edit("POST", `${F}/folders`, { parentId: "root", name: "scans" })).toMatchObject({ status: 409, data: { item: { id: dir.id } } });
  });

  it("answers the file there for contents the family has (ifNew), and finds it by its hash", async () => {
    const a = await upload("a.pdf", "same");
    const again = await upload("b.pdf", "same", { ifNew: 1, source: "inbox" });
    expect([again.status, again.data]).toEqual([200, { item: a.item, duplicate: true }]);
    expect((await edit("GET", `${F}/lookup?hash=${sha("same")}`)).data.item.id).toBe(a.item.id);
    expect((await edit("GET", `${F}/lookup?hash=${sha("new")}`)).status).toBe(404);
    expect((await edit("GET", `${F}/lookup`)).status).toBe(400);
    // Asked for or not, the contents are kept once.
    const copy = await upload("b.pdf", "same");
    expect(copy.status).toBe(201);
    expect(disk().blobs).toEqual([sha("same")]);
    // In the trash it isn't there.
    await edit("POST", `${F}/items/${a.item.id}/trash`);
    await edit("POST", `${F}/items/${copy.item.id}/trash`);
    expect((await edit("GET", `${F}/lookup?hash=${sha("same")}`)).status).toBe(404);
    expect((await upload("c.pdf", "same", { ifNew: 1 })).status).toBe(201);
  });

  it("two uploads of the same contents at once keep one blob, also while one is cleaned up", async () => {
    const [a, b] = await Promise.all([upload("a.pdf", "same"), upload("b.pdf", "same")]);
    expect([a.status, b.status]).toEqual([201, 201]);
    expect(disk()).toEqual({ blobs: [sha("same")], temps: 0 });
    // The last file with them goes while another upload has arrived but isn't written yet.
    for (const i of [a.item, b.item]) await edit("POST", `${F}/items/${i.id}/trash`);
    const temp = await receive(familyId, [Buffer.from("same")]);
    for (const i of [a.item, b.item]) await edit("DELETE", `${F}/items/${i.id}`);
    expect(disk()).toEqual({ blobs: [], temps: 1 });
    const { node } = await addFile(db, familyId, temp, { parentId: "root", name: "c.pdf" }, editorId, now);
    expect(collectBlobs(db, familyId, [sha("same")])).toBe(0);
    expect((await edit("GET", `${F}/items/${node.id}/content`)).bytes.toString()).toBe("same");
    expect(disk()).toEqual({ blobs: [sha("same")], temps: 0 });
  });
});

describe("files: downloading", () => {
  it("serves an attachment with its hash as ETag, and 304 to who has it", async () => {
    const { item: a } = await upload("Kündigung \"1\" (alt).html", "<script>evil()</script>");
    const res = await view("GET", `${F}/items/${a.id}/content`);
    expect(res.status).toBe(200);
    const h = (name: string) => res.headers.get(name);
    expect(h("etag")).toBe(`"${a.hash}"`);
    expect(h("content-type")).toBe("application/octet-stream");
    expect(h("x-content-type-options")).toBe("nosniff");
    expect(h("content-length")).toBe("23");
    expect(h("content-disposition")).toBe("attachment; filename=\"Kundigung _1_ (alt).html\"; filename*=UTF-8''K%C3%BCndigung%20%221%22%20%28alt%29.html");
    const again = await view("GET", `${F}/items/${a.id}/content`, undefined, { "if-none-match": `W/"x", "${a.hash}"` });
    expect([again.status, again.bytes.length]).toEqual([304, 0]);
    expect((await edit("GET", `${F}/items/root/content`)).status).toBe(400);
  });

  it("serves parts", async () => {
    const { item: a } = await upload("a.txt", "0123456789");
    const part = async (range: string, extra: Record<string, string> = {}) => {
      const res = await view("GET", `${F}/items/${a.id}/content`, undefined, { range, ...extra });
      return [res.status, res.bytes.toString(), res.headers.get("content-range")];
    };
    expect(await part("bytes=2-4")).toEqual([206, "234", "bytes 2-4/10"]);
    expect(await part("bytes=7-")).toEqual([206, "789", "bytes 7-9/10"]);
    expect(await part("bytes=-3")).toEqual([206, "789", "bytes 7-9/10"]);
    expect(await part("bytes=5-99")).toEqual([206, "56789", "bytes 5-9/10"]);
    expect(await part("bytes=10-")).toEqual([416, "", "bytes */10"]);
    expect(await part("bytes=1-2,4-5")).toEqual([200, "0123456789", null]);
    expect(await part("bytes=2-4", { "if-range": `"${a.hash}"` })).toEqual([206, "234", "bytes 2-4/10"]);
    expect(await part("bytes=2-4", { "if-range": "\"old\"" })).toEqual([200, "0123456789", null]);
    expect(parseRange("bytes=0-0", 0)).toBe("none");
    expect(parseRange("bytes=-0", 5)).toBe("none");
    expect(parseRange("bytes=4-2", 5)).toBeNull();
    expect(contentDisposition("a%b.txt")).toContain("filename=\"a_b.txt\"");
  });

  it("says so when the contents are gone from the disk", async () => {
    const { item: a } = await upload("a.txt", "x");
    rmSync(join(media.dir, "files"), { recursive: true });
    const log = vi.spyOn(console, "error").mockImplementationOnce(() => {});
    expect((await edit("GET", `${F}/items/${a.id}/content`)).status).toBe(404);
    expect(log).toHaveBeenCalled();
  });
});

describe("files: the tree", () => {
  it("numbers taken names before the extension", () => {
    const taken = (...list: string[]) => (key: string) => list.map(nameKey).includes(key);
    expect(freeName("a.pdf", "file", taken())).toBe("a.pdf");
    expect(freeName("a.pdf", "file", taken("A.PDF", "a 2.pdf"))).toBe("a 3.pdf");
    expect(freeName("Version 1.5 final", "file", taken("Version 1.5 final"))).toBe("Version 1.5 final 2");
    expect(freeName("v1.5", "folder", taken("v1.5"))).toBe("v1.5 2");
    const long = `${"ü".repeat(125)}.pdf`;
    expect(Buffer.byteLength(freeName(long, "file", taken(long)))).toBeLessThanOrEqual(255);
    expect(nameKey("STRASSE")).not.toBe(nameKey("straße"));
    expect(nameKey("ÜBER")).toBe(nameKey("über".normalize("NFD")));
  });

  it("lists a folder by name, page by page", async () => {
    for (const name of ["b.txt", "C.txt", "a.txt"]) await upload(name);
    await folder("Auto");
    expect(await children()).toEqual(["a.txt", "Auto", "b.txt", "C.txt"]);
    const first = await edit("GET", `${F}/items/root/children?limit=3`);
    expect(names(first)).toEqual(["a.txt", "Auto", "b.txt"]);
    const rest = await edit("GET", `${F}/items/root/children?limit=3&cursor=${first.data.nextCursor}`);
    expect([names(rest), rest.data.nextCursor]).toEqual([["C.txt"], null]);
    expect((await edit("GET", `${F}/items/root/children?cursor=nope`)).status).toBe(400);
    expect((await edit("GET", `${F}/items/root/children?limit=0`)).status).toBe(400);
  });

  it("renames and moves; the documents of everything below follow", async () => {
    const top = await folder("Versicherungen");
    const { item: a } = await upload("a.pdf", "a", { folder: "Versicherungen/Auto" });
    const archive = await folder("Archiv");
    const before = await item(a.id);
    const moved = await edit("PATCH", `${F}/items/${top.id}`, { name: "Alt", parentId: archive.id });
    expect(moved.data.item).toMatchObject({ path: "Archiv/Alt", parentId: archive.id });
    const after = await item(a.id);
    expect(after.path).toBe("Archiv/Alt/Auto/a.pdf");
    expect(after.version).not.toBe(before.version);
    expect(doc(a.id)).toMatchObject({ path: "Archiv/Alt/Auto/a.pdf", name: "a.pdf" });
    await edit("PATCH", `${F}/items/${a.id}`, { name: "b.pdf", tags: ["Auto"], mtime: 5 });
    expect(doc(a.id)).toMatchObject({ path: "Archiv/Alt/Auto/b.pdf", name: "b.pdf", tags: '["Auto"]', mtime: 5 });
    // Nothing changed: nothing to tell.
    const same = await item(a.id);
    expect((await edit("PATCH", `${F}/items/${a.id}`, { name: "b.pdf", tags: ["Auto"] })).data.item).toEqual(same);
  });

  it("refuses a folder into itself, a taken name, and the top folder", async () => {
    const a = await folder("A");
    const b = await folder("B", a.id);
    for (const parentId of [a.id, b.id]) {
      expect((await edit("PATCH", `${F}/items/${a.id}`, { parentId })).status).toBe(409);
    }
    const { item: x } = await upload("x.txt", "1");
    const { item: y } = await upload("y.txt", "2");
    expect(await edit("PATCH", `${F}/items/${y.id}`, { name: "X.TXT" })).toMatchObject({ status: 409, data: { item: { id: x.id, name: "x.txt" } } });
    expect((await edit("PATCH", `${F}/items/${y.id}`, { name: "Y.txt" })).data.item.name).toBe("Y.txt");
    expect((await edit("PATCH", `${F}/items/${y.id}`, { parentId: x.id })).status).toBe(400);
    expect((await edit("PATCH", `${F}/items/root`, { name: "x" })).status).toBe(400);
    expect((await edit("POST", `${F}/items/root/trash`)).status).toBe(400);
    expect((await edit("PATCH", `${F}/items/${y.id}`, { name: "../x" })).status).toBe(400);
    // Only paths a document may have.
    let parent = "root";
    for (let i = 0; i < 4; i++) parent = (await folder("n".repeat(250), parent)).id;
    expect((await edit("PATCH", `${F}/items/${a.id}`, { parentId: parent, name: "m".repeat(30) })).status).toBe(400);
    expect((await item(a.id)).path).toBe("A");
  });
});

describe("files: changes", () => {
  const anchor = async (call = edit) => (await call("GET", `${F}/anchor`)).data.anchor as string;
  const changes = (since: string, call = edit, limit?: number) => call("GET", `${F}/changes?${query({ since, ...(limit ? { limit } : {}) })}`);

  it("tells what changed since an anchor, and what went", async () => {
    const start = await anchor();
    const dir = await folder("Auto");
    const { item: a } = await upload("a.txt", "a", { folder: "Auto" });
    const all = await changes(start);
    expect(all.data).toMatchObject({ deleted: [], more: false });
    expect(names(all)).toEqual(["Auto", "a.txt"]);
    expect((await changes(all.data.anchor)).data).toEqual({ items: [], deleted: [], anchor: all.data.anchor, more: false });

    await edit("PATCH", `${F}/items/${dir.id}`, { name: "Kfz" });
    const renamed = await changes(all.data.anchor);
    expect(renamed.data.items.map((i: { path: string }) => i.path)).toEqual(["Kfz", "Kfz/a.txt"]);

    await edit("POST", `${F}/items/${dir.id}/trash`);
    const trashed = await changes(renamed.data.anchor);
    expect(trashed.data.items.map((i: { trashed: boolean; trashedWith: string }) => [i.trashed, i.trashedWith])).toEqual([[true, dir.id], [true, dir.id]]);
    await edit("DELETE", `${F}/items/${dir.id}`);
    expect((await changes(trashed.data.anchor)).data).toMatchObject({ items: [], deleted: [dir.id, a.id] });
  });

  it("goes page by page while writes go on, and loses nothing", async () => {
    const start = await anchor();
    const ids: string[] = [];
    for (const name of ["1", "2", "3", "4", "5"]) ids.push((await upload(name)).item.id);
    const seen: string[] = [];
    let since = start;
    let rounds = 0;
    for (let more = true; more; rounds++) {
      const page = await changes(since, edit, 2);
      seen.push(...names(page));
      since = page.data.anchor;
      more = page.data.more;
      // One seen already and one to come change in between.
      if (rounds === 0) {
        await edit("PATCH", `${F}/items/${ids[0]}`, { name: "1b" });
        await edit("PATCH", `${F}/items/${ids[3]}`, { name: "4b" });
      }
    }
    expect(seen).toEqual(["1", "2", "3", "5", "1b", "4b"]);
    expect((await changes(since)).data.items).toEqual([]);
  });

  it("answers 410 for an anchor it can't go on from", async () => {
    const start = await anchor();
    for (const since of ["nope", Buffer.from('["other",0,"e"]').toString("base64url")]) {
      expect((await changes(since)).status).toBe(410);
    }
    expect((await edit("GET", `${F}/changes`)).status).toBe(400);
    const state = db.select().from(kbFilesState).get()!;
    const ahead = Buffer.from(JSON.stringify([state.epoch, state.change + 1, "e"])).toString("base64url");
    expect((await changes(ahead)).status).toBe(410);
    // An editor's anchor isn't a viewer's: they see other files.
    expect((await changes(start, view)).status).toBe(410);
    expect((await changes(await anchor(view), view)).status).toBe(200);

    // Tombstones are kept for 90 days; whoever asks from before the last one gone starts over.
    const { item: a } = await upload("a.txt");
    const { item: b } = await upload("b.txt");
    const old = await anchor();
    await edit("POST", `${F}/items/${a.id}/trash`);
    await edit("DELETE", `${F}/items/${a.id}`);
    const between = await anchor();
    later(91 * DAY);
    await edit("POST", `${F}/items/${b.id}/trash`);
    await edit("DELETE", `${F}/items/${b.id}`);
    cleanup(db, now);
    expect(db.select().from(kbNodeTombstones).all().map((t) => t.nodeId)).toEqual([b.id]);
    expect((await changes(old)).status).toBe(410);
    expect((await changes(between)).data).toMatchObject({ items: [], deleted: [b.id] });
    // A database brought back from a backup.
    renewFilesEpochs(db);
    expect((await changes(between)).status).toBe(410);
  });

  it("shows viewers nothing an editor left out, anywhere", async () => {
    const { item: a } = await upload("secret.txt", "secret", { folder: "Auto" });
    await edit("PUT", `${F}/items/${a.id}/content?base=${a.hash}`, "secret 2");
    const since = await anchor(view);
    await edit("POST", `/knowledge/documents/${a.documentId}/exclude`, { excluded: true });
    const gone = await changes(since, view);
    expect(gone.data).toMatchObject({ items: [], deleted: [a.id] });
    for (const path of [`/items/${a.id}`, `/items/${a.id}/content`, `/items/${a.id}/content?version=${a.hash}`, `/items/${a.id}/versions`, `/lookup?hash=${sha("secret 2")}`]) {
      expect([path, (await view("GET", F + path)).status]).toEqual([path, 404]);
      expect([path, (await edit("GET", F + path)).status]).toEqual([path, 200]);
    }
    expect(await children(a.parentId, view)).toEqual([]);
    expect(await children(a.parentId)).toEqual(["secret.txt"]);
    expect((await item(a.id)).excluded).toBe(true);
    expect((await view("GET", "/knowledge/status")).data.files.count).toBe(0);
    expect((await edit("GET", "/knowledge/status")).data.files.count).toBe(1);
    await edit("POST", `${F}/items/${a.id}/trash`);
    expect(names(await view("GET", `${F}/trash`))).toEqual([]);
    expect(names(await edit("GET", `${F}/trash`))).toEqual(["secret.txt"]);
    await edit("POST", `${F}/items/${a.id}/restore`);
    expect(doc(a.id).status).toBe("excluded");
    const back = await anchor(view);
    await edit("POST", `/knowledge/documents/${a.documentId}/exclude`, { excluded: false });
    expect(names(await changes(back, view))).toEqual(["secret.txt"]);
  });
});

describe("files: the trash", () => {
  /** A folder with two files, `b` in the trash on its own. */
  async function folderWithTrash() {
    const dir = await folder("Auto");
    const { item: a } = await upload("a.txt", "a", { parentId: dir.id });
    const { item: b } = await upload("b.txt", "b", { parentId: dir.id });
    await edit("POST", `${F}/items/${b.id}/trash`);
    return { dir, a, b };
  }

  it("takes a folder with what is in it and brings back just that", async () => {
    const { dir, a, b } = await folderWithTrash();
    later(1000);
    const trashed = (await edit("POST", `${F}/items/${dir.id}/trash`)).data.item;
    expect(trashed).toMatchObject({ trashed: true, trashedAt: now.toISOString(), trashedWith: dir.id, path: "Auto" });
    expect(await item(a.id)).toMatchObject({ trashed: true, trashedAt: null, trashedWith: dir.id, path: "Auto/a.txt" });
    expect(await item(b.id)).toMatchObject({ trashed: true, trashedWith: b.id });
    expect(await children()).toEqual([]);
    expect(names(await edit("GET", `${F}/trash`))).toEqual(["Auto", "b.txt"]);
    const first = await edit("GET", `${F}/trash?limit=1`);
    expect(names(await edit("GET", `${F}/trash?limit=1&cursor=${first.data.nextCursor}`))).toEqual(["b.txt"]);
    expect(await children(dir.id)).toEqual(["a.txt"]);
    // Nothing in the trash can be changed.
    expect((await edit("PATCH", `${F}/items/${a.id}`, { name: "x" })).status).toBe(409);
    expect((await edit("PUT", `${F}/items/${a.id}/content?base=${a.hash}`, "x")).status).toBe(409);
    expect((await edit("PUT", `${F}/upload?name=x&parentId=${dir.id}`, "x")).status).toBe(409);
    expect((await putText(a.id, a.hash, ["x"])).status).toBe(409);

    expect((await edit("POST", `${F}/items/${dir.id}/restore`)).data.item).toMatchObject({ trashed: false, trashedAt: null, trashedWith: null });
    expect(await children(dir.id)).toEqual(["a.txt"]);
    expect((await item(b.id)).trashedWith).toBe(b.id);
    expect((await edit("POST", `${F}/items/${b.id}/restore`)).data.item.path).toBe("Auto/b.txt");
  });

  it("puts something back above a folder that is in the trash, numbering a taken name", async () => {
    const top = await folder("Top");
    const dir = await folder("Auto", top.id);
    const { item: a } = await upload("a.txt", "a", { parentId: dir.id });
    await edit("POST", `${F}/items/${dir.id}/trash`);
    await upload("A.txt", "other", { parentId: top.id });
    const back = (await edit("POST", `${F}/items/${a.id}/restore`)).data.item;
    expect(back).toMatchObject({ parentId: top.id, name: "a 2.txt", path: "Top/a 2.txt", trashed: false });
    expect(doc(a.id)).toMatchObject({ path: "Top/a 2.txt", trashed: false });
    expect(await children(dir.id)).toEqual([]);
  });

  it("hides the document and its text, and brings both back", async () => {
    const a = await readFile("Police.pdf", "The deductible is 150 euros", { tags: JSON.stringify(["Auto"]) });
    db.update(kbDocuments).set({ summary: "A policy", keywords: '["Versicherung"]', cardStatus: "ready" }).where(eq(kbDocuments.nodeId, a.id)).run();
    const chunk = db.select().from(kbChunks).where(eq(kbChunks.documentId, a.documentId)).get()!;
    const seen = async () => ({
      list: (await view("GET", "/knowledge/documents")).data.documents.length,
      one: (await view("GET", `/knowledge/documents/${a.documentId}`)).status,
      tags: (await view("GET", "/knowledge/tags")).data.tags.length,
      ready: (await view("GET", "/knowledge/status")).data.counts.ready,
      chunks: (await view("GET", "/knowledge/status")).data.chunks,
      passages: searchKnowledge(db, familyId, "deductible").length,
      search: (await view("GET", "/search?q=Police&today=2026-11-01")).data.results?.length ?? (await view("GET", "/search?q=Police&today=2026-11-01")).status,
      sources: chunkSources(db, familyId, [chunk.id]).size,
    });
    const before = await seen();
    expect(before).toMatchObject({ list: 1, one: 200, tags: 1, ready: 1, chunks: 1, passages: 1, sources: 1 });
    await edit("POST", `${F}/items/${a.id}/trash`);
    expect(await seen()).toMatchObject({ list: 0, one: 404, tags: 0, ready: 0, chunks: 0, passages: 0, sources: 0 });
    // Its place can be taken, by path too.
    const { item: b } = await upload("Police.pdf", "another");
    expect(doc(b.id).id).not.toBe(a.documentId);
    await edit("POST", `${F}/items/${b.id}/trash`);
    await edit("POST", `${F}/items/${a.id}/restore`);
    expect(await seen()).toEqual(before);
    expect(doc(a.id)).toMatchObject({ summary: "A policy", cardStatus: "ready", status: "ready" });
  });

  it("deletes for good only from the trash, with the document and contents nobody else has", async () => {
    const a = await readFile("a.pdf", "words");
    const { item: copy } = await upload("copy.pdf", "a.pdfwords");
    const { item: b } = await upload("b.txt", "only b");
    await edit("PUT", `${F}/items/${b.id}/content?base=${b.hash}`, "b again");
    expect((await edit("DELETE", `${F}/items/${a.id}`)).status).toBe(409);
    for (const i of [a, b]) await edit("POST", `${F}/items/${i.id}/trash`);
    expect((await edit("DELETE", `${F}/items/${a.id}`)).data).toEqual({ ok: true });
    expect((await edit("GET", `${F}/items/${a.id}`)).status).toBe(404);
    expect(db.select().from(kbDocuments).where(eq(kbDocuments.id, a.documentId)).get()).toBeUndefined();
    expect(db.select().from(kbChunks).all()).toEqual([]);
    expect(disk().blobs).toContain(copy.hash);
    await edit("DELETE", `${F}/items/${b.id}`);
    expect(disk()).toEqual({ blobs: [copy.hash], temps: 0 });
    expect(db.select().from(kbVersions).all()).toEqual([]);
  });

  it("deleting a folder for good leaves what was trashed on its own before", async () => {
    const { dir, a, b } = await folderWithTrash();
    await edit("POST", `${F}/items/${dir.id}/trash`);
    await edit("DELETE", `${F}/items/${dir.id}`);
    expect((await edit("GET", `${F}/items/${a.id}`)).status).toBe(404);
    expect(names(await edit("GET", `${F}/trash`))).toEqual(["b.txt"]);
    expect((await edit("POST", `${F}/items/${b.id}/restore`)).data.item.path).toBe("b.txt");
    expect((await edit("GET", `${F}/items/${b.id}/content`)).bytes.toString()).toBe("b");
  });

  it("is emptied after 30 days, with earlier versions, leftovers and unneeded contents", async () => {
    const { item: a } = await upload("a.txt", "a1", { folder: "Auto" });
    const { item: b } = await upload("b.txt", "b1");
    await edit("PUT", `${F}/items/${b.id}/content?base=${b.hash}`, "b2");
    await edit("POST", `${F}/items/${a.parentId}/trash`);
    expect(cleanup(db, later(29 * DAY)).files).toBe(0);
    expect((await edit("GET", `${F}/items/${b.id}/content?version=${b.hash}`)).bytes.toString()).toBe("b1");
    overrideSettings({ modules: { disabled: ["knowledge"] } });
    expect(cleanup(db, later(2 * DAY)).files).toBe(0);
    resetSettings();
    expect(cleanup(db, now).files).toBe(2); // the folder, the version
    expect(names(await edit("GET", `${F}/trash`))).toEqual([]);
    expect(disk().blobs).toEqual([sha("b2")]);
    expect(db.select().from(kbNodeTombstones).all()).toHaveLength(2);

    // What a server that died left behind: an old temporary file and contents without a file.
    const dir = join(media.dir, "files", familyId);
    const stray = (content: string, days: number, family = dir) => {
      const hash = sha(content);
      const path = join(family, hash.slice(0, 2), hash);
      mkdirSync(join(path, ".."), { recursive: true });
      writeFileSync(path, content);
      utimesSync(path, new Date(now.getTime() - days * DAY), new Date(now.getTime() - days * DAY));
      return path;
    };
    stray("old stray", 31);
    // Newer ones may be what a database brought back from a copy doesn't know, and a family this
    // database doesn't know at all another one's: originals, so they stay.
    stray("new stray", 29);
    const unknown = stray("unknown", 400, join(media.dir, "files", "11111111-2222-3333-4444-555555555555"));
    for (const [name, age] of [["old.part", 2], ["new.part", 0]] as const) {
      const path = join(dir, ".tmp", name);
      writeFileSync(path, "x");
      utimesSync(path, new Date(now.getTime() - age * 3_600_000), new Date(now.getTime() - age * 3_600_000));
    }
    expect(sweepFiles(db, now)).toEqual({ temps: 1, blobs: 1 });
    expect(disk()).toEqual({ blobs: [sha("b2"), sha("new stray")].sort(), temps: 1 });
    expect(existsSync(unknown)).toBe(true);
  });

  it("goes with the family", async () => {
    await upload("a.txt", "a");
    const alone = makeFamily(db, editorId).id;
    await filesCaller(db, alone, editorId)("PUT", `${F}/upload?name=x`, "x");
    deleteFamily(db, { id: editorId }, alone);
    expect(existsSync(join(media.dir, "files", alone))).toBe(false);
    expect(db.select().from(kbNodes).where(eq(kbNodes.familyId, alone)).all()).toEqual([]);
    expect(disk().blobs).toHaveLength(1);
  });
});

describe("files: new contents", () => {
  it("takes them only over the contents the device knows, and keeps the earlier ones", async () => {
    const a = await readFile("a.txt", "first words");
    const put = (base: string, content: string) => edit("PUT", `${F}/items/${a.id}/content?${query({ base, hash: sha(content), mtime: 7 })}`, content);
    later(1000);
    const second = await put(a.hash, "second");
    expect(second.data.item).toMatchObject({ id: a.id, hash: sha("second"), size: 6, mtime: 7, documentId: a.documentId });
    const clash = await put(a.hash, "third");
    expect(clash).toMatchObject({ status: 409, data: { error: "The file changed meanwhile", item: { hash: sha("second") } } });
    // Sent again after a lost answer: fine.
    expect((await put(a.hash, "second")).status).toBe(200);
    expect((await edit("PUT", `${F}/items/${a.id}/content?base=${sha("second")}&hash=${sha("x")}`, "y")).status).toBe(422);
    expect((await edit("PUT", `${F}/items/${a.id}/content`, "y")).status).toBe(400);
    expect((await edit("PUT", `${F}/items/root/content?base=${a.hash}`, "y")).status).toBe(400);
    expect(disk()).toEqual({ blobs: [a.hash, sha("second")].sort(), temps: 0 });

    // The old words can't be found any more; the file waits for a device to read it.
    expect(searchKnowledge(db, familyId, "first")).toEqual([]);
    expect(doc(a.id)).toMatchObject({ id: a.documentId, status: "pending", reader: 0, text: "[]", summary: null, hash: sha("second"), size: 6 });

    expect((await edit("GET", `${F}/items/${a.id}/versions`)).data).toMatchObject({
      current: { hash: sha("second"), size: 6, mtime: 7, replacedAt: null },
      versions: [{ hash: a.hash, size: a.size, mtime: a.mtime, replacedAt: now.toISOString() }],
    });
    expect((await edit("GET", `${F}/items/${a.id}/content?version=${a.hash}`)).bytes.toString()).toBe("a.txtfirst words");
    expect((await edit("GET", `${F}/items/${a.id}/content?version=${sha("nope")}`)).status).toBe(404);
    const back = await edit("POST", `${F}/items/${a.id}/versions/${a.hash}/restore`);
    expect(back.data.item).toMatchObject({ hash: a.hash, size: a.size });
    expect((await edit("GET", `${F}/items/${a.id}/versions`)).data.versions.map((v: { hash: string }) => v.hash)).toEqual([sha("second")]);
    expect((await edit("POST", `${F}/items/${a.id}/versions/${sha("nope")}/restore`)).status).toBe(404);
  });
});

describe("files: their documents", () => {
  it("a file no device has read is listed as unread and never indexed as empty", async () => {
    const { item: a } = await upload("a.pdf", "a");
    await index();
    expect(doc(a.id)).toMatchObject({ status: "pending", reader: 0, indexedAt: null });
    expect((await edit("GET", "/knowledge/documents")).data.documents[0]).toMatchObject({ id: a.documentId, nodeId: a.id, unread: true, status: "pending", keywords: [] });
    expect((await edit("GET", "/knowledge/status")).data).toMatchObject({
      working: 0,
      counts: { pending: 1, ready: 0 },
      files: { count: 1, bytes: 1, trashed: 0, unread: 1, new: 0 },
    });
    expect(names(await edit("GET", `${F}/unread?reader=2`))).toEqual(["a.pdf"]);

    // Left out and let back in, it still waits for a device.
    await edit("POST", `/knowledge/documents/${a.documentId}/exclude`, { excluded: true });
    expect(names(await edit("GET", `${F}/unread?reader=2`))).toEqual([]);
    await edit("POST", `/knowledge/documents/${a.documentId}/exclude`, { excluded: false });
    await index();
    expect(doc(a.id)).toMatchObject({ status: "pending", reader: 0 });

    expect(await putText(a.id, sha("other"), ["x"])).toMatchObject({ status: 409 });
    expect(await putText(a.id, a.hash, ["Some words"])).toMatchObject({ status: 202, data: { id: a.documentId, status: "pending" } });
    expect((await edit("GET", "/knowledge/status")).data).toMatchObject({ working: 1, files: { unread: 0 } });
    await index();
    expect(doc(a.id)).toMatchObject({ status: "ready", reader: 2, cardStatus: "pending" });
    expect(searchKnowledge(db, familyId, "words")).toHaveLength(1);
    expect(names(await edit("GET", `${F}/unread?reader=2`))).toEqual([]);
    // A device read nothing from it: read all the same.
    const { item: b } = await upload("b.pdf", "b");
    await putText(b.id, b.hash, []);
    await index();
    expect(doc(b.id)).toMatchObject({ status: "ready", reader: 2, cardStatus: "none" });
    expect((await edit("PUT", `${F}/items/root/text`, { hash: a.hash, reader: 1, pages: [] })).status).toBe(400);
  });

  it("asks again for PDFs and images a newer reader reads better, and once for the assistant's scans", async () => {
    const { item: pdf } = await upload("a.PDF", "a");
    const { item: txt } = await upload("b.txt", "b");
    for (const i of [pdf, txt]) await putText(i.id, i.hash, ["text"]);
    const unread = async (reader: number) => names(await edit("GET", `${F}/unread?reader=${reader}`));
    expect(await unread(2)).toEqual([]);
    expect(await unread(3)).toEqual(["a.PDF"]);
    await index();
    // A newer reader with the same text: the card stays, nothing is read again.
    await putText(pdf.id, pdf.hash, ["text"], { reader: 3 });
    expect(doc(pdf.id)).toMatchObject({ status: "ready", reader: 3 });
    // Other text from no newer reader doesn't count, unless asked for.
    await putText(pdf.id, pdf.hash, ["other"], { reader: 3 });
    expect(doc(pdf.id).text).toBe('["text"]');
    await putText(pdf.id, pdf.hash, ["other"], { reader: 3, reread: true });
    expect(doc(pdf.id)).toMatchObject({ text: '["other"]', status: "pending" });

    db.insert(aiSettings).values({ familyId, baseUrl: "https://ai.test/v1", model: "m", updatedAt: NOW } as typeof aiSettings.$inferInsert).run();
    await edit("PATCH", "/knowledge/folder", { aiScans: true });
    expect(await unread(3)).toEqual(["a.PDF"]);
    await putText(pdf.id, pdf.hash, ["other"], { reader: 3, scansChecked: true });
    expect(await unread(3)).toEqual([]);
    // The pages go to the document, as ever.
    const scan = await edit("PUT", `/knowledge/documents/${pdf.documentId}/pages/1/scan?hash=${pdf.hash}`, Buffer.from([0xff, 0xd8, 0xff, 0xe0]), { "content-type": "image/jpeg" });
    expect(scan.status).toBe(202);
  });

  it("offers a name standing in for a text to a device that reads the format, whose text replaces it", async () => {
    const { item: word } = await upload("Brief.DOCX", "w");
    const { item: txt } = await upload("Notiz.txt", "t");
    await putText(txt.id, txt.hash, ["Notiz"]);
    // An iPhone can't read Word: it sends the name for now.
    expect(await putText(word.id, word.hash, ["Brief.DOCX\nBrief"], { reader: 1, byName: true })).toMatchObject({ status: 202 });
    await index();
    expect(doc(word.id)).toMatchObject({ status: "ready", byName: true, reader: 1 });
    expect(searchKnowledge(db, familyId, "Brief")).toHaveLength(1);
    const unread = async (q: string) => (await edit("GET", `${F}/unread?reader=2${q}`)).data;
    // The iPhone isn't asked again; a Mac, which reads Word, is (and the server says it takes names).
    expect(await unread("&reads=rtf")).toMatchObject({ items: [], byName: true });
    expect(names({ data: await unread("&reads=RTF,doc,docx,odt,../x") })).toEqual(["Brief.DOCX"]);
    // Another name never replaces it, nor does a name replace real text.
    await putText(word.id, word.hash, ["Brief.DOCX\nBrief\nOther"], { reader: 1, byName: true });
    expect(doc(word.id).text).toBe(JSON.stringify(["Brief.DOCX\nBrief"]));
    // The Mac's text replaces it, and it isn't offered again.
    await putText(word.id, word.hash, ["Sehr geehrte Damen und Herren"], { reader: 1 });
    expect(doc(word.id)).toMatchObject({ text: JSON.stringify(["Sehr geehrte Damen und Herren"]), byName: false, status: "pending" });
    expect((await unread("&reads=docx")).items).toEqual([]);
    await putText(word.id, word.hash, ["Brief.DOCX\nBrief"], { reader: 1, byName: true });
    expect(doc(word.id)).toMatchObject({ text: JSON.stringify(["Sehr geehrte Damen und Herren"]), byName: false });
    expect((await edit("PUT", `${F}/items/${word.id}/text`, { hash: word.hash, reader: 1, pages: ["x"], byName: "yes" })).status).toBe(400);
  });

  it("pages the unread files", async () => {
    for (const name of ["a.pdf", "b.pdf", "c.pdf"]) await upload(name);
    const first = await edit("GET", `${F}/unread?limit=2`);
    const rest = await edit("GET", `${F}/unread?limit=2&cursor=${first.data.nextCursor}`);
    expect([...names(first), ...names(rest)].sort()).toEqual(["a.pdf", "b.pdf", "c.pdf"]);
    expect(rest.data.nextCursor).toBeNull();
  });

  it("marks imported files new until an editor has looked or filed them", async () => {
    const { item: a } = await upload("a.pdf", "a", { source: "inbox" });
    const { item: b } = await upload("b.pdf", "b", { source: "inbox" });
    await upload("c.pdf", "c");
    expect(a.isNew).toBe(true);
    const fresh = async () => (await edit("GET", "/knowledge/documents?new=1")).data.documents.map((d: { name: string; isNew: boolean }) => [d.name, d.isNew]);
    expect((await fresh()).sort()).toEqual([["a.pdf", true], ["b.pdf", true]]);
    expect((await edit("GET", "/knowledge/status")).data.files.new).toBe(2);
    expect((await edit("PATCH", `${F}/items/${a.id}`, { tags: ["Auto"] })).data.item.isNew).toBe(true);
    expect((await edit("PATCH", `${F}/items/${a.id}`, { reviewed: true })).data.item.isNew).toBe(false);
    expect((await edit("PATCH", `${F}/items/${b.id}`, { name: "Brief.pdf" })).data.item.isNew).toBe(false);
    expect(await fresh()).toEqual([]);
    expect((await edit("PATCH", `${F}/items/${b.id}`, { reviewed: false })).data.item.isNew).toBe(true);
    expect((await edit("PATCH", `${F}/items/${b.id}`, { reviewed: "yes" })).status).toBe(400);
  });

  it("reports the backup", async () => {
    db.insert(backupState).values({ id: 1, lastAt: NOW, databaseAt: NOW, pending: 3, error: "refused", updatedAt: NOW }).run();
    const backup = async () => (await view("GET", "/knowledge/status")).data.backup;
    expect(await backup()).toEqual({ configured: false, lastAt: NOW.toISOString(), databaseAt: NOW.toISOString(), pending: 3, error: "refused", problem: null });
    const problem = { code: "missing", documents: 2, photos: 0, unmounted: true };
    db.update(backupState).set({ problem: JSON.stringify(problem) }).run();
    expect(await backup()).toMatchObject({ error: "refused", problem });
  });

  it("the family search gives the file of a document, none left out or trashed", async () => {
    const a = await readFile("Police.pdf", "deductible");
    const find = async (call = view) =>
      JSON.parse(JSON.stringify((await call("GET", "/search?q=Police&today=2026-11-01")).data)) as { hits?: unknown; results?: unknown };
    const text = JSON.stringify(await find());
    expect(text).toContain(`"nodeId":"${a.id}"`);
    await edit("POST", `/knowledge/documents/${a.documentId}/exclude`, { excluded: true });
    expect(JSON.stringify(await find())).not.toContain(a.id);
    await edit("POST", `/knowledge/documents/${a.documentId}/exclude`, { excluded: false });
    await edit("POST", `${F}/items/${a.id}/trash`);
    expect(JSON.stringify(await find(edit))).not.toContain(a.id);
  });

  it("lists a card's keywords", async () => {
    const a = await readFile("Police.pdf", "deductible");
    db.update(kbDocuments).set({ keywords: '["Versicherung","Selbstbeteiligung"]' }).where(eq(kbDocuments.nodeId, a.id)).run();
    expect((await view("GET", "/knowledge/documents")).data.documents[0].keywords).toEqual(["Versicherung", "Selbstbeteiligung"]);
  });
});

describe("files: documents of a linked folder", () => {
  let folderId: string;
  const entry = (path: string, content: string, tags: string[] = []) => ({ path, size: content.length, mtime: 1000, hash: sha(content), tags });
  const linked = async (path: string, content: string, tags: string[] = []) => {
    const res = await edit("PUT", "/knowledge/documents", { folderId, ...entry(path, content, tags), pages: [`text of ${content}`] });
    await index();
    return res.data.id as string;
  };
  const manifest = (files: ReturnType<typeof entry>[]) => edit("POST", "/knowledge/manifest", { folderId, files });
  const byId = (id: string) => db.select().from(kbDocuments).where(eq(kbDocuments.id, id)).get()!;

  beforeEach(async () => {
    folderId = (await edit("POST", "/knowledge/folder")).data.folder.id;
  });

  it("the file of one takes it over with its text, card, person and sources", async () => {
    const id = await linked("Auto/Police.pdf", "x", ["Auto"]);
    db.update(kbDocuments).set({ summary: "A policy", cardStatus: "ready", personUserId: editorId }).where(eq(kbDocuments.id, id)).run();
    const chunks = db.select().from(kbChunks).all();
    const res = await upload("Police.pdf", "x", { folder: "Versicherungen", source: "inbox", ifNew: 1 });
    expect(res.item).toMatchObject({ documentId: id, tags: ["Auto"], isNew: false });
    expect(byId(id)).toMatchObject({
      nodeId: res.item.id,
      path: "Versicherungen/Police.pdf",
      status: "ready",
      reader: 1,
      summary: "A policy",
      cardStatus: "ready",
      personUserId: editorId,
    });
    expect(db.select().from(kbChunks).all()).toEqual(chunks);
    expect(db.select().from(kbDocuments).all()).toHaveLength(1);
  });

  it("prefers the one at the path, brings back a missing one, keeps one left out so", async () => {
    const first = await linked("a.pdf", "same");
    const second = await linked("b.pdf", "same");
    expect((await upload("b.pdf", "same")).item.documentId).toBe(second);
    expect((await upload("c.pdf", "same")).item.documentId).toBe(first);

    const gone = await linked("gone.pdf", "gone");
    db.update(kbDocuments).set({ status: "missing", missingSince: NOW }).where(eq(kbDocuments.id, gone)).run();
    expect((await upload("gone.pdf", "gone")).item.documentId).toBe(gone);
    expect(byId(gone)).toMatchObject({ status: "ready", missingSince: null });

    const out = await linked("out.pdf", "out");
    await edit("POST", `/knowledge/documents/${out}/exclude`, { excluded: true });
    const o = await upload("out.pdf", "out");
    expect(o.item).toMatchObject({ documentId: out, excluded: true });
    expect((await view("GET", `${F}/items/${o.item.id}`)).status).toBe(404);
  });

  it("the folder moving over: a file changed since it was read keeps its document at that path", async () => {
    const id = await linked("Auto/Police.pdf", "old", ["Auto"]);
    db.update(kbDocuments).set({ summary: "Old", cardStatus: "ready", personUserId: editorId }).where(eq(kbDocuments.id, id)).run();
    // Not for the inbox: an unrelated file of that name.
    const other = await upload("Police.pdf", "unrelated", { folder: "Auto", source: "inbox" });
    expect(other.item.isNew).toBe(true);
    expect(other.item.documentId).not.toBe(id);
    // The name is taken here by now: the number isn't part of where the folder has it.
    const res = await upload("Police.pdf", "new", { folder: "Auto", source: "folder", rename: 1, ifNew: 1 });
    expect(res.item).toMatchObject({ documentId: id, path: "Auto/Police 2.pdf", tags: ["Auto"], isNew: false });
    expect(byId(id)).toMatchObject({
      nodeId: res.item.id,
      path: "Auto/Police 2.pdf",
      hash: sha("new"),
      status: "pending",
      reader: 0,
      text: "[]",
      summary: null,
      cardStatus: "pending",
      personUserId: editorId,
    });
    expect(db.select().from(kbChunks).where(eq(kbChunks.documentId, id)).all()).toEqual([]);
    // Never New, also without a document; the contents count before the path; left out stays so.
    expect((await upload("fresh.pdf", "fresh", { source: "folder" })).item.isNew).toBe(false);
    const byHash = await linked("x.pdf", "X");
    const byPath = await linked("y.pdf", "Y");
    expect((await upload("y.pdf", "X", { source: "folder" })).item.documentId).toBe(byHash);
    expect(byId(byPath).nodeId).toBeNull();
    const out = await linked("out.pdf", "out");
    await edit("POST", `/knowledge/documents/${out}/exclude`, { excluded: true });
    expect((await upload("out.pdf", "out 2", { source: "folder" })).item).toMatchObject({ documentId: out, excluded: true });
  });

  it("the folder moving over: a file it held twice leaves one document, the one with the file", async () => {
    const a = await linked("a.pdf", "same");
    const b = await linked("Kopie/b.pdf", "same");
    const other = await linked("c.pdf", "same");
    const first = await upload("a.pdf", "same", { source: "folder", ifNew: 1 });
    expect(first.item.documentId).toBe(a);
    // From the inbox nothing of the folder goes.
    expect((await upload("b.pdf", "same", { folder: "Kopie", source: "inbox", ifNew: 1 })).data.duplicate).toBe(true);
    expect(byId(b)).toBeDefined();
    const again = await upload("b.pdf", "same", { folder: "Kopie", source: "folder", ifNew: 1 });
    expect([again.status, again.data.duplicate, again.item.id]).toEqual([200, true, first.item.id]);
    expect(byId(b)).toBeUndefined();
    expect(byId(a).nodeId).toBe(first.item.id);
    expect(byId(other)).toBeDefined(); // its own upload is still to come
    // Other contents at the path aren't that file's.
    const changed = await linked("d.pdf", "D");
    await upload("d.pdf", "same", { source: "folder", ifNew: 1 });
    expect(byId(changed)).toBeDefined();
  });

  it("folder-moved removes what was gone from the folder before, nothing else", async () => {
    const kept = await linked("kept.pdf", "kept");
    const gone = await linked("gone.pdf", "gone");
    const unlisted = await linked("unlisted.pdf", "unlisted");
    const { item: a } = await upload("a.pdf", "a", { source: "folder" });
    db.update(kbDocuments).set({ status: "missing", missingSince: NOW }).where(eq(kbDocuments.id, gone)).run();
    db.update(kbDocuments).set({ missingSince: NOW }).where(eq(kbDocuments.id, unlisted)).run();
    db.update(kbDocuments).set({ missingSince: NOW }).where(eq(kbDocuments.id, a.documentId)).run();
    const moved = (id: unknown) => edit("POST", `${F}/folder-moved`, { folderId: id });
    expect((await moved("another")).status).toBe(404);
    expect((await moved(undefined)).status).toBe(404);
    expect((await edit("GET", `${F}/folder-moved`)).status).toBe(405);
    expect(await moved(folderId)).toMatchObject({ status: 200, data: { removed: 2, left: 1 } });
    expect([gone, unlisted].map(byId)).toEqual([undefined, undefined]);
    expect(byId(kept).status).toBe("ready");
    expect(byId(a.documentId).nodeId).toBe(a.id);
    expect((await moved(folderId)).data).toEqual({ removed: 0, left: 1 });
  });

  it("an older app's manifest and uploads leave the files' documents alone", async () => {
    const { item: a } = await upload("a.pdf", "server");
    await putText(a.id, a.hash, ["server text"]);
    await index();
    const before = byId(a.documentId);
    const id = await linked("b.pdf", "folder");

    // Not listed, for hours and weeks: not missing, not pruned.
    await manifest([entry("b.pdf", "folder")]);
    later(2 * 60 * 60 * 1000);
    await manifest([entry("b.pdf", "folder")]);
    cleanup(db, later(40 * DAY));
    expect(byId(a.documentId)).toEqual(before);
    // Listed under another name: not moved, not asked for. The same path with other contents is the folder's own.
    const res = await manifest([entry("b.pdf", "folder"), entry("moved.pdf", "server", ["X"]), entry("a.pdf", "mine")]);
    expect(res.data.upload).toEqual(["a.pdf"]);
    const own = await linked("a.pdf", "mine");
    expect(own).not.toBe(a.documentId);
    // An upload of what the server has changes nothing.
    const dup = await edit("PUT", "/knowledge/documents", { folderId, ...entry("z.pdf", "server"), pages: ["old app's text"] });
    expect(dup).toMatchObject({ status: 202, data: { id: a.documentId, status: "ready" } });
    expect(byId(a.documentId)).toEqual(before);
    expect(byId(id).status).toBe("ready");
  });

  it("choosing another folder drops the linked folder's documents, not the files'", async () => {
    const { item: a } = await upload("a.pdf", "server");
    await putText(a.id, a.hash, ["server words"]);
    await index();
    const id = await linked("b.pdf", "folder");
    await edit("PATCH", "/knowledge/folder", { aiScans: true });
    const next = (await edit("POST", "/knowledge/folder", { replace: true })).data.folder;
    expect(next).toMatchObject({ aiScans: true, lastManifestAt: null });
    expect(next.id).not.toBe(folderId);
    expect(byId(id)).toBeUndefined();
    expect(byId(a.documentId)).toMatchObject({ folderId: next.id, status: "ready" });
    expect(searchKnowledge(db, familyId, "words")).toHaveLength(1);
    expect((await manifest([entry("x.pdf", "x")])).status).toBe(404);
  });
});

it("the migration keeps the documents there are, their chunks and the index", () => {
  const sqlite = new Database(":memory:");
  sqlite.pragma("foreign_keys = ON");
  applyMigrations(sqlite, (tag) => tag < "0042");
  sqlite.exec(`
    insert into families(id, name, created_at, updated_at) values ('f', 'F', 1, 1);
    insert into kb_folders(id, family_id, created_at) values ('k', 'f', 1);
    insert into kb_documents(id, family_id, folder_id, path, name, hash, status, created_at, updated_at) values ('d', 'f', 'k', 'a.pdf', 'a.pdf', 'h', 'ready', 1, 1);
    insert into kb_chunks(document_id, family_id, seq, page, text) values ('d', 'f', 0, 1, 'Kündigung');`);
  applyMigrations(sqlite, (tag) => tag >= "0042");
  const found = () => sqlite.prepare("select count(*) from kb_chunks_fts where kb_chunks_fts match 'kundigung'").pluck().get();
  expect(sqlite.prepare("select id, node_id, trashed, reader from kb_documents").all()).toEqual([{ id: "d", node_id: null, trashed: 0, reader: 1 }]);
  expect(found()).toBe(1);
  expect(sqlite.pragma("foreign_key_check")).toEqual([]);
  // A file deleted for good takes its document, chunks and index along.
  sqlite.exec(`
    insert into kb_nodes(id, family_id, kind, name, name_key, change, created_at, updated_at) values ('n', 'f', 'file', 'a', 'a', 1, 1, 1);
    update kb_documents set node_id = 'n';
    delete from kb_nodes;`);
  expect(sqlite.prepare("select count(*) from kb_documents").pluck().get()).toBe(0);
  expect(sqlite.prepare("select count(*) from kb_chunks").pluck().get()).toBe(0);
  expect(found()).toBe(0);
});
