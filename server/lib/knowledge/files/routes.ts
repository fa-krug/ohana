// The family's files on the server (/api/v1/families/{id}/knowledge/files…). Members read (GET),
// editors change; what an editor left out doesn't exist for viewers (404, not listed, `deleted`
// in the changes). An {item} is items.ts' FileItem; "root" works as an id. Every file is directly
// in the root: there are no folders (any more), tags sort the files.
//
// GET    /items/{id}                          {item}
// GET    /items/root/children?cursor=&limit=  {items, nextCursor} (the files, by name)
// GET    /anchor                              {anchor}
// GET    /changes?since=&limit=               {items, deleted: [id], anchor, more}; 410: read everything anew
// GET    /items/{id}/content[?version=<hash>] the bytes (Range, ETag: "<hash>", an attachment)
// POST   /folders                             400: folders aren't used any more (older apps still ask)
// PUT    /upload?name=&hash=&mtime=&tags=&finderTags=&peopleEdited=&tagColors=&folder=&ifNew=&rename=&source=   (bytes) → 201 / 200 {item, duplicate}
//                                             (always into the root; `folder`'s parts become tags; parentId
//                                             is ignored, 400 when it names a file; source: inbox = *New*;
//                                             folder = the linked folder moving here; finderTags, sent with
//                                             `tags` and winning over it: a member's name makes them one of
//                                             the new file's people (after its document's), the rest are tags;
//                                             peopleEdited=1: an editor chose them, so they are exactly
//                                             its people, also none: the card no longer guesses;
//                                             a duplicate changes nothing)
// POST   /folder-moved                        {folderId} → {removed, left} (the linked folder is on the server now)
// GET    /lookup?hash=                        {item} | 404
// PUT    /items/{id}/content?base=&hash=&mtime=   (bytes) → {item}
// PATCH  /items/{id}                          {name?, parentId? (only the root), tags? | finderTags?, tagColors?, mtime?, reviewed?} → {item}
//                                             (tagColors {tag: color}: Finder's colors, taken for tags the family hasn't colored)
//                                             (finderTags: the tags and people's names as Finder shows them; a
//                                             person's name keeps them, a member's adds them, the rest are tags)
// POST   /items/{id}/trash | restore          {item} (trash {parentId: the root, name}: back in the trash as it was)
// DELETE /items/{id}                          {ok} (only from the trash)
// GET    /trash?cursor=&limit=                {items, nextCursor} (the latest first)
// GET    /items/{id}/versions                 {current, versions: [{hash, size, mtime, writtenAt, author, replacedAt}]}
//                                             (author: {id, name} or null; the current one's replacedAt is null)
// POST   /items/{id}/versions/{hash}/restore  {item}
// GET    /unread?reader=&reads=&cursor=&limit= {items, nextCursor, byName} (files a device should read; `reads`: extensions whose name-only texts it reads)
// PUT    /items/{id}/text                     {hash, reader, pages, reread?, scansChecked?, byName?} → 202 {id, status}
//
// A 409 about another file (a taken name, other contents than `base`) is {error, item}: the file
// in the way, or the file as it is now. Only editors get there, who see everything. 507: the disk is full.

import type { Ctx, Loaded } from "@/lib/api/family-api";
import { HttpError, json } from "@/lib/api/http";
import { MAX_DOCUMENT_PEOPLE, cleanPages, parseJsonArray } from "../documents";
import { type TagColor, adoptTagColors, cleanTagColors } from "../tag-colors";
import { requireFolder } from "../folders";
import { scansEnabled } from "../scans";
import { MAX_TAGS, cleanCount, cleanFolderFilter, cleanHash, cleanReader, cleanTags, readLimitedBody } from "../input";
import { receiveBody } from "./blobs";
import { serveContents } from "./content";
import { folderMoved, storeFileText } from "./entries";
import { patchFinderTags, splitNewFinderTags } from "./finder-tags";
import { DEFAULT_PAGE, MAX_PAGE, type Viewer, anchorOf, changesSince, childrenOf, itemOf, lookup, trashOf, unreadOf, versionsOf, visibleNode } from "./items";
import { cleanNodeName } from "./names";
import { FileConflict, type TrashPlace, addFile, patchNode, purgeNode, replaceContents, restoreNode, restoreVersion, trashNode } from "./store";
import { ROOT, type NodeRow, findNode, requireNode, requireVersion } from "./tree";

/** A text upload's body (2 MB of text as JSON). */
const MAX_TEXT_BODY = 8_000_000;

const notFound = () => new HttpError(404, "Not found");
const notAllowed = () => new HttpError(405, "Method not allowed");

/** Routes below /knowledge/files; `loaded` is checked for the method already (GET: members). */
export async function handleFiles(ctx: Ctx, loaded: Loaded): Promise<Response> {
  const viewer: Viewer = { canEdit: loaded.access === "edit" };
  try {
    return await route(ctx, loaded.family.id, viewer);
  } catch (err) {
    if (err instanceof FileConflict) return json({ error: err.message, item: itemOf(ctx.db, err.node, viewer) }, 409);
    throw err;
  }
}

/** 405 for another method. */
function only(ctx: Ctx, ...methods: string[]): void {
  if (!methods.includes(ctx.method)) throw notAllowed();
}

const answer = (ctx: Ctx, node: NodeRow, viewer: Viewer, status = 200) => json({ item: itemOf(ctx.db, node, viewer) }, status);

async function route(ctx: Ctx, familyId: string, viewer: Viewer): Promise<Response> {
  const [, , part, id, action, hash, last, ...more] = ctx.rest;
  if (more.length) throw notFound();
  if (part !== "items") {
    if (id !== undefined) throw notFound();
    return filesRoute(ctx, familyId, part, viewer);
  }
  if (id === undefined) throw notFound();
  if (action === "versions") return versionsRoute(ctx, familyId, id, hash, last, viewer);
  if (hash !== undefined) throw notFound();
  return action === undefined ? itemRoute(ctx, familyId, id, viewer) : itemActionRoute(ctx, familyId, id, action, viewer);
}

/** /knowledge/files/{part}: all of the family's files. */
async function filesRoute(ctx: Ctx, familyId: string, part: string | undefined, viewer: Viewer): Promise<Response> {
  const { db } = ctx;
  const p = ctx.url.searchParams;
  switch (part) {
    case "anchor":
      only(ctx, "GET");
      return json({ anchor: anchorOf(db, familyId, viewer) });
    case "changes": {
      only(ctx, "GET");
      const since = p.get("since");
      if (!since) throw new HttpError(400, "since is required");
      return json(changesSince(db, familyId, since, viewer, limitOf(p)));
    }
    case "lookup":
      only(ctx, "GET");
      return json({ item: lookup(db, familyId, cleanHash(p.get("hash")), viewer) });
    case "trash":
      only(ctx, "GET");
      return json(trashOf(db, familyId, viewer, pageOf(p)));
    case "unread":
      only(ctx, "GET");
      // `byName`: this server takes a name standing in for a text (PUT …/text `byName`).
      return json({
        ...unreadOf(db, familyId, viewer, { ...pageOf(p), reader: cleanReader(number(p, "reader")), reads: cleanReads(p.get("reads")) }),
        byName: true,
      });
    case "folders":
      only(ctx, "POST");
      throw new HttpError(400, "Folders aren't used any more: use tags");
    case "folder-moved": {
      only(ctx, "POST");
      const body = await readLimitedBody(ctx.req, 10_000);
      return json(folderMoved(db, requireFolder(db, familyId, body.folderId)));
    }
    case "upload":
      only(ctx, "PUT");
      return uploadRoute(ctx, familyId, viewer);
    default:
      throw notFound();
  }
}

/** …/items/{id}/versions[/{hash}/restore] */
async function versionsRoute(ctx: Ctx, familyId: string, id: string, hash: string | undefined, last: string | undefined, viewer: Viewer): Promise<Response> {
  if (hash === undefined) {
    only(ctx, "GET");
    return json(versionsOf(ctx.db, familyId, id, viewer));
  }
  if (last !== "restore") throw notFound();
  only(ctx, "POST");
  return answer(ctx, restoreVersion(ctx.db, familyId, id, cleanHash(hash), ctx.requireUser().id, ctx.now), viewer);
}

/** …/items/{id} */
async function itemRoute(ctx: Ctx, familyId: string, id: string, viewer: Viewer): Promise<Response> {
  const { db, method, now } = ctx;
  only(ctx, "GET", "PATCH", "DELETE");
  if (method === "GET") return answer(ctx, visibleNode(db, familyId, id, viewer), viewer);
  if (method === "PATCH") {
    const body = await readLimitedBody(ctx.req, 100_000);
    const tagColors = cleanTagColors(body.tagColors);
    const { finderTags, ...patch } = cleanPatch(body);
    const node = finderTags ? patchFinderTags(db, familyId, id, patch, finderTags, now) : patchNode(db, familyId, id, patch, now);
    if (Object.keys(tagColors).length) {
      adoptTagColors(db, familyId, tagColors, parseJsonArray<string>(node.tags) ?? [], now);
      return answer(ctx, requireNode(db, familyId, id), viewer);
    }
    return answer(ctx, node, viewer);
  }
  purgeNode(db, familyId, id, now);
  return json({ ok: true });
}

/** …/items/{id}/{action} */
async function itemActionRoute(ctx: Ctx, familyId: string, id: string, action: string, viewer: Viewer): Promise<Response> {
  const { db, now } = ctx;
  switch (action) {
    case "children":
      only(ctx, "GET");
      return json(childrenOf(db, familyId, id, viewer, pageOf(ctx.url.searchParams)));
    case "content":
      only(ctx, "GET", "PUT");
      return ctx.method === "GET" ? downloadRoute(ctx, familyId, id, viewer) : contentRoute(ctx, familyId, id, viewer);
    case "trash":
      only(ctx, "POST");
      return answer(ctx, trashNode(db, familyId, id, now, cleanPlace(await readLimitedBody(ctx.req, 10_000))), viewer);
    case "restore":
      only(ctx, "POST");
      return answer(ctx, restoreNode(db, familyId, id, now), viewer);
    case "text":
      only(ctx, "PUT");
      return textRoute(ctx, familyId, id);
    default:
      throw notFound();
  }
}

// ---- input ----

/** A whole number of the query, undefined when it isn't given. */
function number(p: URLSearchParams, field: string): number | undefined {
  const raw = p.get(field);
  if (raw === null || raw === "") return undefined;
  return cleanCount(/^\d{1,16}$/.test(raw) ? Number(raw) : NaN, field);
}

function limitOf(p: URLSearchParams): number {
  const limit = number(p, "limit");
  if (limit === 0) throw new HttpError(400, "limit must be a whole number ≥ 1");
  return Math.min(limit ?? DEFAULT_PAGE, MAX_PAGE);
}

const pageOf = (p: URLSearchParams) => ({ cursor: p.get("cursor") || null, limit: limitOf(p) });

function flag(p: URLSearchParams, field: string): boolean {
  const raw = p.get(field);
  return raw === "1" || raw === "true";
}

function cleanId(v: unknown, field: string): string {
  if (typeof v !== "string" || !v || v.length > 100) throw new HttpError(400, `${field} must be an id ("${ROOT}")`);
  return v;
}

function tagsParam(raw: string | null, field = "tags", max = MAX_TAGS): string[] | undefined {
  if (!raw) return undefined;
  let list: unknown;
  try {
    list = JSON.parse(raw);
  } catch {
    throw new HttpError(400, `${field} must be a JSON list of strings`);
  }
  return cleanTags(list, field, max);
}

/** Upload's `finderTags`: tags and people's names together. */
const finderTagsParam = (raw: string | null) => tagsParam(raw, "finderTags", MAX_TAGS + MAX_DOCUMENT_PEOPLE) ?? [];

/** Upload's `tagColors`: JSON {tag: color}, the colors Finder gave its tags. */
function tagColorsParam(raw: string | null): Record<string, TagColor> {
  if (raw === null || raw === "") return {};
  try {
    return cleanTagColors(JSON.parse(raw));
  } catch (e) {
    if (e instanceof HttpError) throw e;
    throw new HttpError(400, "tagColors must be JSON");
  }
}

function cleanBoolean(v: unknown, field: string): boolean | undefined {
  if (v === undefined) return undefined;
  if (typeof v !== "boolean") throw new HttpError(400, `${field} must be true or false`);
  return v;
}

function cleanPatch(body: Record<string, unknown>) {
  const { name, parentId, tags, finderTags, mtime, reviewed } = body;
  if (tags !== undefined && finderTags !== undefined) throw new HttpError(400, "tags or finderTags, not both");
  return {
    // Tags and people's names together.
    ...(finderTags !== undefined ? { finderTags: cleanTags(finderTags, "finderTags", MAX_TAGS + MAX_DOCUMENT_PEOPLE) } : {}),
    ...(name !== undefined ? { name: cleanNodeName(name) } : {}),
    ...(parentId !== undefined ? { parentId: cleanId(parentId, "parentId") } : {}),
    ...(tags !== undefined ? { tags: cleanTags(tags) } : {}),
    ...(mtime !== undefined ? { mtime: cleanCount(mtime, "mtime") } : {}),
    ...(reviewed !== undefined ? { reviewed: cleanBoolean(reviewed, "reviewed") } : {}),
  };
}

/** The body of …/trash: empty, or the name a restored file had in the trash (the undo of a
 *  restore). `parentId` (the root) and `withParent` are what older apps send: there are no folders. */
function cleanPlace(body: Record<string, unknown>): TrashPlace | undefined {
  if (body.parentId === undefined) return undefined;
  cleanBoolean(body.withParent, "withParent");
  return { parentId: cleanId(body.parentId, "parentId"), name: cleanNodeName(body.name), withParent: false };
}

// ---- the bytes ----

/** Everything that can be checked is, before the bytes come; a taken name only with them there
 *  (an answer before the upload's end may not reach the app). */
async function uploadRoute(ctx: Ctx, familyId: string, viewer: Viewer): Promise<Response> {
  const p = ctx.url.searchParams;
  const source = p.get("source") as "inbox" | "folder" | null;
  if (source !== null && source !== "inbox" && source !== "folder") throw new HttpError(400, "source can only be inbox or folder");
  // Files go to the root: an older app's folder (gone now) says nothing, a file can't hold one.
  const parentId = p.get("parentId");
  if (parentId && findNode(ctx.db, familyId, cleanId(parentId, "parentId"))?.kind === "file") throw new HttpError(400, "The parent isn't a folder");
  // Finder's list wins over `tags` (an app sends both: an older server takes the list as tags).
  const finder = p.get("finderTags") !== null ? splitNewFinderTags(ctx.db, familyId, finderTagsParam(p.get("finderTags"))) : null;
  const input = {
    name: cleanNodeName(p.get("name")),
    folder: cleanFolderFilter(p.get("folder")),
    mtime: number(p, "mtime"),
    tags: finder ? finder.tags : tagsParam(p.get("tags")),
    people: finder?.people,
    peopleEdited: flag(p, "peopleEdited"),
    ifNew: flag(p, "ifNew"),
    rename: flag(p, "rename"),
    source,
  };
  const hash = p.get("hash") ? cleanHash(p.get("hash")) : null;
  const tagColors = tagColorsParam(p.get("tagColors"));
  const userId = ctx.requireUser().id;
  const temp = await receiveBody(familyId, ctx.req, hash);
  const { node, duplicate } = await addFile(ctx.db, familyId, temp, input, userId, ctx.now);
  if (Object.keys(tagColors).length) adoptTagColors(ctx.db, familyId, tagColors, parseJsonArray<string>(node.tags) ?? [], ctx.now);
  const after = Object.keys(tagColors).length ? requireNode(ctx.db, familyId, node.id) : node;
  return json({ item: itemOf(ctx.db, after, viewer), duplicate }, duplicate ? 200 : 201);
}

async function contentRoute(ctx: Ctx, familyId: string, id: string, viewer: Viewer): Promise<Response> {
  const p = ctx.url.searchParams;
  const base = cleanHash(p.get("base"), "base");
  const hash = p.get("hash") ? cleanHash(p.get("hash")) : null;
  const mtime = number(p, "mtime");
  const userId = ctx.requireUser().id;
  requireNode(ctx.db, familyId, id);
  const temp = await receiveBody(familyId, ctx.req, hash);
  return answer(ctx, await replaceContents(ctx.db, familyId, id, temp, { base, mtime }, userId, ctx.now), viewer);
}

async function downloadRoute(ctx: Ctx, familyId: string, id: string, viewer: Viewer): Promise<Response> {
  const node = visibleNode(ctx.db, familyId, id, viewer);
  if (node.kind !== "file") throw new HttpError(400, "The top has no contents");
  const asked = ctx.url.searchParams.get("version");
  const hash = asked ? cleanHash(asked, "version") : node.hash!;
  const { size } = hash === node.hash ? node : requireVersion(ctx.db, node.id, hash);
  return serveContents(ctx.req, familyId, { hash, name: node.name, size });
}

/** `reads` of GET …/unread: the file extensions the device reads that another may not ("doc,docx,odt"):
 *  lower case letters and digits, at most 20 of at most 10 characters; others are left out. */
function cleanReads(v: string | null): string[] {
  if (!v) return [];
  const exts = v.split(",").map((e) => e.trim().toLowerCase()).filter((e) => /^[a-z0-9]{1,10}$/.test(e));
  return [...new Set(exts)].slice(0, 20);
}

async function textRoute(ctx: Ctx, familyId: string, id: string): Promise<Response> {
  const body = await readLimitedBody(ctx.req, MAX_TEXT_BODY);
  const input = {
    hash: cleanHash(body.hash),
    reader: cleanReader(body.reader),
    pages: cleanPages(body.pages),
    reread: cleanBoolean(body.reread, "reread") ?? false,
    // Only while the pages may follow: a device may not know yet that they may not.
    scansChecked: (cleanBoolean(body.scansChecked, "scansChecked") ?? false) && scansEnabled(ctx.db, familyId),
    byName: cleanBoolean(body.byName, "byName") ?? false,
  };
  return json(storeFileText(ctx.db, familyId, id, input, ctx.now), 202);
}
