// The knowledge base of the family API (/api/v1/families/{id}/knowledge…). Members read it (the
// GET routes); everything else is the editors' (viewers get 403). Viewers never see excluded
// documents (left out by an editor): not listed, 404 by id.
//
// GET   /knowledge/folder                      {folder: {id, createdAt, lastManifestAt, lastManifestDevice, aiScans} | null}
// POST  /knowledge/folder                      {replace?} → {folder} (201 when this made it; replace: a new one, the old one's documents gone)
// PATCH /knowledge/folder                      {aiScans} → {folder} (404 without one; for older apps: `aiScans` stays on, always)
// GET  /knowledge/status                       {folder | null, counts: {pending, ready, failed, missing, excluded}, chunks, cards, cardCounts, scans, aiScans, aiConsent: {needed, allowed, host}, working,
//                                                files: {count, bytes, trashed, unread, new}, backup: {configured, lastAt, databaseAt, pending, error}}
// POST /knowledge/cards                        {all?} → 202 {queued, cardCounts} (cards written again: the older ones and failed, or all; 409 while none are made: without the family's AI)
// POST /knowledge/manifest                     {folderId, device?, files: [{path, size, mtime, hash | null, tags, reader?}]} → {upload: [path]}
// PUT  /knowledge/documents                    {folderId, path, hash, size, mtime, tags, reader?, reread?, scansChecked?, pages: [text]} → 202 {id, status}
// PUT  /knowledge/documents/{id}/pages/{page}/scan?hash=&force=   (image/jpeg) → 202 {page, status} (scans.ts)
// GET  /knowledge/documents?q=&tag=&folder=&person=&status=&new=&cursor=&limit=   {documents, nextCursor}
// GET  /knowledge/documents/{id}               {document} (with the card's facts and the chunks)
// PATCH /knowledge/documents/{id}              {people: [member id], peopleEdited?} → {document} (whose it is, in order; a new card no longer changes it unless peopleEdited: false; agent tokens 403)
// POST /knowledge/documents/{id}/reindex       202 {document}
// POST /knowledge/documents/{id}/exclude       {excluded} → {document}
// POST /knowledge/documents/{id}/card          202 {document} (the card made again; 409 unless ready with text)
// GET  /knowledge/tags                         {tags: [{tag, count, color?}]} (the documents' tags, then those added that none carries, count 0)
// POST /knowledge/tags                         {tag} → 201 {tags} added to the family's list; 200 {tags} when it has it already (case ignored; agent tokens 403)
// POST /knowledge/tags/rename                  {from, to} → {tags, changed, kept} (on every file on the server, the trash too, and the list; `kept`: linked folders' documents with it, which only their device changes; agent tokens 403)
// POST /knowledge/tags/remove                  {tag} → {tags, changed, kept} (the same)
// POST /knowledge/tags/color                   {tag, color: gray|green|purple|blue|yellow|red|orange|null} → {tags} (Finder's palette; the tag's files change for the devices; 404 for a tag the family hasn't; agent tokens 403)
//      /knowledge/files/…                      the files themselves, on the server (files/routes.ts)

import type { Ctx, Loaded } from "@/lib/api/family-api";
import { HttpError, json } from "@/lib/api/http";
import type { Db } from "@/lib/db";
import { backupStatus } from "@/lib/maintenance/s3/status";
import { cardsOn } from "./card";
import { DOCUMENTS_NOT_ALLOWED, documentsConsent } from "./consent";
import {
  STATUSES,
  type DocumentStatus,
  cleanPages,
  cleanPeople,
  countCards,
  countWorking,
  countDocuments,
  getDocument,
  listDocuments,
  listTags,
  reindexDocument,
  remakeCard,
  rewriteCards,
  setDocumentPeople,
  setExcluded,
  uploadDocument,
} from "./documents";
import { filesStatus } from "./files/items";
import { handleFiles } from "./files/routes";
import { ensureFolder, folderDto, getFolder, replaceFolder, requireFolder, keepAiScans } from "./folders";
import { cleanFileInfo, cleanFolderFilter, readLimitedBody } from "./input";
import { applyManifest, cleanDevice, cleanManifestFiles } from "./manifest";
import { putPageScan, scansEnabled } from "./scans";
import { addFamilyTag, existingTag, newTag, retagFamily } from "./tags";
import { cleanTagColor, setTagColor } from "./tag-colors";

/** Request bodies: a manifest of 20 000 files, an upload's 2 MB of text as JSON. */
const MAX_MANIFEST_BODY = 16_000_000;
const MAX_UPLOAD_BODY = 8_000_000;

/** Routes /families/{id}/knowledge[/…]; null for anything else. */
export function handleKnowledge(ctx: Ctx): Promise<Response> | null {
  if (ctx.rest[0] !== "knowledge") return null;
  return ctx.load(ctx.method === "GET" ? "view" : "edit").then((loaded) => (ctx.rest[1] === "files" ? handleFiles(ctx, loaded) : route(ctx, loaded)));
}

const notFound = () => new HttpError(404, "Not found");
const notAllowed = () => new HttpError(405, "Method not allowed");

function route(ctx: Ctx, { family, access }: Loaded): Promise<Response> {
  const [, part, id, action, ...more] = ctx.rest;
  const { method } = ctx;
  const familyId = family.id;
  const viewer = access !== "edit";
  if (part === "documents" && id !== undefined && action === "pages" && more.length === 2 && more[1] === "scan") {
    if (method === "PUT") return scanRoute(ctx, familyId, id, more[0]);
    throw notAllowed();
  }
  if (more.length) throw notFound();
  switch (part) {
    case "folder":
      if (id !== undefined) throw notFound();
      if (method === "GET") return folderRoute(ctx, familyId);
      if (method === "POST") return createFolderRoute(ctx, familyId);
      if (method === "PATCH") return patchFolderRoute(ctx, familyId);
      throw notAllowed();
    case "status":
      if (id !== undefined) throw notFound();
      if (method === "GET") return statusRoute(ctx, familyId, viewer);
      throw notAllowed();
    case "cards":
      if (id !== undefined) throw notFound();
      if (method === "POST") return rewriteCardsRoute(ctx, familyId);
      throw notAllowed();
    case "manifest":
      if (id !== undefined) throw notFound();
      if (method === "POST") return manifestRoute(ctx, familyId);
      throw notAllowed();
    case "tags":
      if (action !== undefined) throw notFound();
      if (id === undefined) {
        if (method === "GET") return Promise.resolve(json({ tags: listTags(ctx.db, familyId) }));
        if (method === "POST") return addTagRoute(ctx, familyId);
        throw notAllowed();
      }
      if (id === "rename" || id === "remove") {
        if (method === "POST") return retagRoute(ctx, familyId, id);
        throw notAllowed();
      }
      if (id === "color") {
        if (method === "POST") return colorTagRoute(ctx, familyId);
        throw notAllowed();
      }
      throw notFound();
    case "documents":
      if (id === undefined) {
        if (method === "GET") return listRoute(ctx, familyId, viewer);
        if (method === "PUT") return uploadRoute(ctx, familyId);
        throw notAllowed();
      }
      if (action === undefined) {
        if (method === "GET") return Promise.resolve(json({ document: documentFor(ctx, familyId, id, viewer) }));
        if (method === "PATCH") return patchDocumentRoute(ctx, familyId, id);
        throw notAllowed();
      }
      if (action === "reindex") {
        if (method === "POST") return Promise.resolve(json({ document: reindexDocument(ctx.db, familyId, id, ctx.now) }, 202));
        throw notAllowed();
      }
      if (action === "card") {
        if (method === "POST") return Promise.resolve(json({ document: remakeCard(ctx.db, familyId, id, ctx.now) }, 202));
        throw notAllowed();
      }
      if (action === "exclude") {
        if (method === "POST") return excludeRoute(ctx, familyId, id);
        throw notAllowed();
      }
      throw notFound();
    default:
      throw notFound();
  }
}

async function folderRoute(ctx: Ctx, familyId: string): Promise<Response> {
  const folder = getFolder(ctx.db, familyId);
  return json({ folder: folder ? folderDto(folder) : null });
}

/** The family's folder, made on first use; with `{replace: true}` a new one in place of the old. */
async function createFolderRoute(ctx: Ctx, familyId: string): Promise<Response> {
  const body = await readLimitedBody(ctx.req, 10_000);
  if (body.replace !== undefined && typeof body.replace !== "boolean") throw new HttpError(400, "replace must be true or false");
  const userId = ctx.requireUser().id;
  if (body.replace) return json({ folder: folderDto(replaceFolder(ctx.db, familyId, userId, ctx.now)) }, 201);
  const { folder, created } = ensureFolder(ctx.db, familyId, userId, ctx.now);
  return json({ folder: folderDto(folder) }, created ? 201 : 200);
}

/** The switch of older apps, `aiScans` (the assistant reads the knowledge base: the documents'
 *  summaries and keywords are written, every page of PDFs and images goes to the family's AI): it is
 *  always on now, so either answer leaves it on. */
async function patchFolderRoute(ctx: Ctx, familyId: string): Promise<Response> {
  const body = await readLimitedBody(ctx.req, 10_000);
  if (typeof body.aiScans !== "boolean") throw new HttpError(400, "aiScans must be true or false");
  return json({ folder: folderDto(keepAiScans(ctx.db, familyId)) });
}

/** The settings screen's view: the folder (with the last manifest), documents by status, chunks,
 *  the cards by status (`cardCounts`, countCards), whether scans can be read (`scans`: the family's AI set up, the assistant on, the documents allowed to go there),
 *  that consent (`aiConsent`, consent.ts: `needed` while only an editor's is missing),
 *  whether the family has its AI read the knowledge base (`aiScans`) and so whether cards are made (`cards`: both),
 *  how many documents the worker still has to finish (`working`, countWorking), the files on the
 *  server (`files`, a viewer's without those left out) and how their backup is doing (`backup`). */
async function statusRoute(ctx: Ctx, familyId: string, viewer: boolean): Promise<Response> {
  const folder = getFolder(ctx.db, familyId);
  const { counts, chunks } = countDocuments(ctx.db, familyId);
  const cards = cardsOn(ctx.db, familyId);
  const scans = scansEnabled(ctx.db, familyId);
  const consent = documentsConsent(ctx.db, familyId);
  // Always on once the family has a folder (migration 0048); none yet: nothing to read.
  const aiScans = folder?.aiScans ?? false;
  return json({
    folder: folder ? folderDto(folder) : null,
    counts,
    chunks,
    cards,
    cardCounts: countCards(ctx.db, familyId),
    scans,
    aiScans,
    aiConsent: { needed: consent.ready && !consent.allowed, allowed: consent.allowed, host: consent.host },
    working: countWorking(ctx.db, familyId, { cards, scans, aiScans }),
    files: filesStatus(ctx.db, familyId, { canEdit: !viewer }),
    backup: backupStatus(ctx.db),
  });
}

/** Settings → Knowledge's *Read All* (with the assistant on): the cards made before keywords and
 *  the failed ones, or with `{all: true}` every card, wait for the worker again (one AI request
 *  each). 409 while no cards are made. */
async function rewriteCardsRoute(ctx: Ctx, familyId: string): Promise<Response> {
  const body = await readLimitedBody(ctx.req, 10_000);
  if (body.all !== undefined && typeof body.all !== "boolean") throw new HttpError(400, "all must be true or false");
  const { ready, allowed } = documentsConsent(ctx.db, familyId);
  if (!ready) throw new HttpError(409, "The family's AI isn't set up, so no summaries are written");
  if (!allowed) throw new HttpError(409, DOCUMENTS_NOT_ALLOWED);
  if (!cardsOn(ctx.db, familyId)) throw new HttpError(409, "The assistant doesn't read the knowledge base, so no summaries are written");
  const queued = rewriteCards(ctx.db, familyId, { all: body.all === true }, ctx.now);
  return json({ queued, cardCounts: countCards(ctx.db, familyId) }, 202);
}

async function scanRoute(ctx: Ctx, familyId: string, id: string, page: string): Promise<Response> {
  return json(await putPageScan(ctx.db, familyId, id, page, ctx.url.searchParams, ctx.req, ctx.now), 202);
}

async function manifestRoute(ctx: Ctx, familyId: string): Promise<Response> {
  const body = await readLimitedBody(ctx.req, MAX_MANIFEST_BODY);
  const folder = requireFolder(ctx.db, familyId, body.folderId);
  const device = cleanDevice(body.device);
  const files = cleanManifestFiles(body.files);
  return json(applyManifest(ctx.db, folder, files, ctx.now, device));
}

async function uploadRoute(ctx: Ctx, familyId: string): Promise<Response> {
  const body = await readLimitedBody(ctx.req, MAX_UPLOAD_BODY);
  const folder = requireFolder(ctx.db, familyId, body.folderId);
  if (body.reread !== undefined && typeof body.reread !== "boolean") throw new HttpError(400, "reread must be true or false");
  if (body.scansChecked !== undefined && typeof body.scansChecked !== "boolean") throw new HttpError(400, "scansChecked must be true or false");
  // Checked only counts while the pages may follow: a device may not know yet that they may not.
  const input = { ...cleanFileInfo(body, "body"), pages: cleanPages(body.pages), reread: body.reread === true, scansChecked: body.scansChecked === true && scansEnabled(ctx.db, familyId) };
  const { id, status } = uploadDocument(ctx.db, familyId, folder.id, input, ctx.now);
  return json({ id, status }, 202);
}

/** A document by id; an excluded one isn't a viewer's (404, as an unknown id). */
function documentFor(ctx: Ctx, familyId: string, id: string, viewer: boolean) {
  const document = getDocument(ctx.db, familyId, id);
  if (viewer && document.status === "excluded") throw notFound();
  return document;
}

/** The status asked for, null for none; what was left out is only for editors (403). */
function statusParam(raw: string | null, viewer: boolean): DocumentStatus | null {
  const status = (raw || null) as DocumentStatus | null;
  if (status !== null && !STATUSES.includes(status)) throw new HttpError(400, `status must be one of ${STATUSES.join(", ")}`);
  if (viewer && status === "excluded") throw new HttpError(403, "Only editors see the documents left out");
  return status;
}

async function listRoute(ctx: Ctx, familyId: string, viewer: boolean): Promise<Response> {
  const p = ctx.url.searchParams;
  const status = statusParam(p.get("status"), viewer);
  const rawLimit = p.get("limit");
  const limit = rawLimit ? Number(rawLimit) : undefined;
  if (limit !== undefined && (!Number.isInteger(limit) || limit < 1)) throw new HttpError(400, "limit must be a whole number ≥ 1");
  const person = p.get("person") || null;
  if (person !== null && person.length > 100) throw new HttpError(400, "person is not a member's id");
  return json(
    listDocuments(ctx.db, familyId, {
      q: p.get("q"),
      tag: p.get("tag") || null,
      folder: cleanFolderFilter(p.get("folder")),
      person,
      status,
      isNew: p.get("new") === "1" || p.get("new") === "true",
      cursor: p.get("cursor") || null,
      limit,
    }),
  );
}

async function excludeRoute(ctx: Ctx, familyId: string, id: string): Promise<Response> {
  const body = await readLimitedBody(ctx.req, 10_000);
  if (typeof body.excluded !== "boolean") throw new HttpError(400, "excluded must be true or false");
  return json({ document: setExcluded(ctx.db, familyId, id, body.excluded, ctx.now) });
}

/** Whose a document is (the edit view's people): `{people: [member id]}`, in order; with
 *  `peopleEdited: false` (the assistant's undo) a new card's person changes them again. */
async function patchDocumentRoute(ctx: Ctx, familyId: string, id: string): Promise<Response> {
  const body = await readLimitedBody(ctx.req, 10_000);
  const people = cleanPeople(ctx.db, familyId, body.people);
  if (body.peopleEdited !== undefined && typeof body.peopleEdited !== "boolean") throw new HttpError(400, "peopleEdited must be true or false");
  setDocumentPeople(ctx.db, familyId, id, people, ctx.now, body.peopleEdited !== false);
  return json({ document: getDocument(ctx.db, familyId, id) });
}

/** Settings → Knowledge's tags: a tag added to the family's list before any file has it. */
async function addTagRoute(ctx: Ctx, familyId: string): Promise<Response> {
  const body = await readLimitedBody(ctx.req, 10_000);
  const { added } = addFamilyTag(ctx.db, familyId, newTag(body.tag, "tag"), ctx.now);
  return json({ tags: listTags(ctx.db, familyId) }, added ? 201 : 200);
}

/** Settings → Knowledge's tags: a tag's color (`{tag, color}`, null: none), which Finder and Files show. */
async function colorTagRoute(ctx: Ctx, familyId: string): Promise<Response> {
  const body = await readLimitedBody(ctx.req, 10_000);
  const tag = existingTag(body.tag, "tag");
  setTagColor(ctx.db, familyId, tag, cleanTagColor(body.color === undefined ? null : body.color), ctx.now);
  return json({ tags: listTags(ctx.db, familyId) });
}

/** Settings → Knowledge's tags: a tag renamed (`{from, to}`) or removed (`{tag}`) on every file on
 *  the server and on the family's list. Documents of linked folders keep it (`kept`): their tags are
 *  the device's. */
async function retagRoute(ctx: Ctx, familyId: string, op: "rename" | "remove"): Promise<Response> {
  const body = await readLimitedBody(ctx.req, 10_000);
  const from = existingTag(op === "rename" ? body.from : body.tag, op === "rename" ? "from" : "tag");
  const to = op === "rename" ? newTag(body.to, "to") : null;
  const { files, kept } = retagFamily(ctx.db, familyId, from, to, ctx.now);
  return json({ tags: listTags(ctx.db, familyId), changed: files.length, kept });
}
