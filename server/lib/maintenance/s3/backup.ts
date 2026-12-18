// The backup to S3-compatible storage (the server's settings, Settings → Administration), run by the worker. Incremental: one run
// uploads the files of MEDIA_ROOT the bucket doesn't have yet and then the newest nightly database
// copy, or, when files changed since the last copy and an hour has gone by, one made now (copies.ts).
// That copy is chosen (made) before the files are listed and goes up after them, so whatever a
// database copy in the bucket refers to is there too.
//
// `backup_objects` remembers what was uploaded, so a run without anything new costs a look at the
// folder and no request. It is only a memory: a full run (after a start, with every new database copy,
// else once a day) compares it with what the bucket really holds, so another bucket, another key or an
// object deleted there is noticed and made good.
//
// Nothing is deleted in a hurry: a file that is gone here stays in the bucket for GONE_DAYS, and
// longer while a database copy there may still refer to it. A media folder that is suddenly empty (a
// disk that isn't mounted) is an error, not thousands of files gone. A document or photo the database has is
// never gone, whatever the disk says: its copy stays, and is fetched back (missing.ts).
//
// What members get to see of a problem is problem.ts; the rest is in the log.

import { createHash } from "node:crypto";
import { createReadStream } from "node:fs";
import { stat } from "node:fs/promises";
import { join } from "node:path";
import { eq, inArray } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { backupObjects, backupState } from "@/lib/db/schema";
import { newestBackup } from "@/lib/maintenance/backup";
import { FILES_DIR } from "@/lib/knowledge/files/blobs";
import { mediaRoot } from "@/lib/meals/images/config";
import { JobRunner } from "@/lib/settle";
import { type S3ClientOptions, S3Client, S3Error } from "./client";
import { serverSettings } from "@/lib/settings/current";
import { type BackupS3Config, backupConfigOf, configWarnings } from "./config";
import { keyId } from "./crypto";
import { BETWEEN_KEEP, BETWEEN_MS, type BetweenCopy, type DatabaseCopy, copySignature, databaseCopy, filesSignature, makeBetweenCopy } from "./copies";
import { fetchBack, isReferred, lackingContents, looksUnmounted, neededFiles } from "./missing";
import { isMarkedMediaRoot, listMedia, markMediaRoot, type MediaFile } from "./media";
import { BackupObjects, blobHash, checked } from "./objects";
import { BackupProblem, type Problem, logMessage, problemText, publicProblem } from "./problem";

/** How long what is gone here stays in the bucket. */
export const GONE_DAYS = 30;
const DAY_MS = 24 * 60 * 60_000;
/** Waits after a failed run, the last one again and again. */
const BACKOFF_MS = [60_000, 5 * 60_000, 15 * 60_000, 60 * 60_000];
/** The state's time is renewed at least this often, though nothing was there to do. */
const RENEW_MS = 60 * 60_000;
/** The state is written at most this often while files go up. */
const PROGRESS_MS = 5000;
const READ_BYTES = 1024 * 1024;
/** Rows per statement (SQLite's limit on bound variables). */
const BATCH = 400;

type Row = typeof backupObjects.$inferSelect;

export interface BackupRun {
  uploaded: number;
  /** The database copy uploaded by this run, or null. */
  database: string | null;
  /** Objects deleted: files gone for long, and old database copies. */
  deleted: number;
  /** Documents and photos that were missing here and came back from the bucket. */
  fetched: number;
  /** What isn't as it should be although the run went through: documents or photos missing on the server. */
  problem: Problem | null;
}

export interface BackupRunOptions {
  db: Db;
  config: BackupS3Config;
  client: S3Client;
  mediaRoot: string;
  backupDir: string;
  /** Database copies kept in the bucket; 0: none are made, none go up. */
  keep: number;
  /** Compare with what the bucket holds, and delete what is due. */
  full: boolean;
  /** Documents and photos asked for in vain, and when, and those that never were in the bucket; kept
   *  between the runs. */
  tried?: Map<string, number>;
  unheard?: Set<string>;
  now?: () => Date;
  log?: (msg: string) => void;
}

/** Writes the state's row (the given fields). */
export function saveState(db: Db, values: Partial<typeof backupState.$inferInsert>, now: Date): void {
  db.insert(backupState)
    .values({ id: 1, ...values, updatedAt: now })
    .onConflictDoUpdate({ target: backupState.id, set: { ...values, updatedAt: now } })
    .run();
}

/** The state's columns for a problem: the code for the app, the sentence for older ones; null: none. */
const problemColumns = (problem: Problem | null) => ({
  problem: problem && JSON.stringify(problem),
  error: problem && problemText(problem),
});

const files = (n: number) => `${n} ${n === 1 ? "file" : "files"}`;

/** "3 files and ohana-2026-01-02.db uploaded, 1 old objects deleted". */
const doneText = (done: BackupRun) =>
  `${files(done.uploaded)}${done.database ? ` and ${done.database}` : ""} uploaded${done.deleted ? `, ${done.deleted} old objects deleted` : ""}`;

const readState = (db: Db) => db.select().from(backupState).where(eq(backupState.id, 1)).get();

/** One run. Throws when the storage can't be used (then the database copy didn't go up either), or at
 *  its end when some files couldn't be read; what went up is remembered either way. */
export async function runBackup(opts: BackupRunOptions): Promise<BackupRun> {
  const { db, client, config, keep } = opts;
  const now = opts.now ?? (() => new Date());
  const log = opts.log ?? (() => {});
  const objects = new BackupObjects(config);
  const state = readState(db);

  // Chosen first: the files it refers to are on the disk by now, so they're in the list below.
  const nightly = keep > 0 ? newestBackup(opts.backupDir) : null;
  const full = opts.full || (nightly !== null && nightly !== state?.lastDatabase);
  const copies = full ? await objects.databases(client) : null;
  // A copy of that name in the bucket is never replaced: on the day of a restore it is the good one.
  const nightlyWaits = nightly !== null && copies !== null && !copies.some((c) => c.name === nightly);

  let between: BetweenCopy | null = null;
  let copyError: unknown = null;
  if (keep > 0 && !nightlyWaits && betweenIsDue(db, state, now())) {
    // Without it the files still go up.
    between = await makeBetweenCopy(db, opts.backupDir, now()).catch((err) => {
      copyError = err;
      return null;
    });
  }
  try {
    const send = nightlyWaits ? await nightlyCopy(join(opts.backupDir, nightly), nightly, now()) : between;
    return await runWith({ ...opts, now, log }, { objects, state, full, copies, send, nightly, copyError });
  } finally {
    between?.remove();
  }
}

/** The nightly copy to send. When it was made, the disk says: its file was begun then (where a file
 *  system doesn't know that, when it was last written). */
async function nightlyCopy(path: string, name: string, now: Date): Promise<NonNullable<Prepared["send"]>> {
  const { birthtimeMs, mtimeMs } = await stat(path);
  const madeAt = new Date(Math.min(birthtimeMs > 0 ? birthtimeMs : mtimeMs, mtimeMs, now.getTime()));
  return { name, path, filesState: copySignature(path), madeAt };
}

/** Whether files changed since the newest copy in the bucket was made, and that is an hour ago. */
function betweenIsDue(db: Db, state: typeof backupState.$inferSelect | undefined, now: Date): boolean {
  if (state?.databaseAt && now.getTime() - state.databaseAt.getTime() < BETWEEN_MS) return false;
  const files = filesSignature(db);
  return files !== "" && files !== state?.filesState;
}

interface Prepared {
  objects: BackupObjects;
  state: typeof backupState.$inferSelect | undefined;
  full: boolean;
  /** The database copies in the bucket, if they were asked for. */
  copies: DatabaseCopy[] | null;
  /** The database copy to send after the files. */
  send: { name: string; path: string; filesState: string | null; madeAt: Date } | null;
  /** The newest nightly copy on this server. */
  nightly: string | null;
  /** Why none could be made. */
  copyError: unknown;
}

type RunOptions = BackupRunOptions & { now: () => Date; log: (msg: string) => void };

async function runWith(opts: RunOptions, prepared: Prepared): Promise<BackupRun> {
  const { db, now, log } = opts;
  const { objects, state, full, send, nightly } = prepared;
  let { copies } = prepared;
  const run: BackupRun = { uploaded: 0, database: null, deleted: 0, fetched: 0, problem: null };

  const rows = new Map<string, Row>(db.select().from(backupObjects).all().map((r) => [r.path, r]));
  const onDisk = await mediaHere(opts.mediaRoot, rows);
  const here = new Map(onDisk.map((f) => [f.path, f]));
  // Fails the run when the database can't say: then nothing counts as gone, and nothing is deleted.
  const needed = neededFiles(db);
  if (full) await compare(opts, objects, rows, onDisk, (path) => needed.has(path) && !here.has(path), now(), log);

  const lacking = await lackingContents(opts.mediaRoot, needed, here, full);
  markGone(db, rows, (path) => here.has(path) || needed.has(path), now());
  const waiting = onDisk.filter((f) => {
    const row = rows.get(f.path);
    return !row || row.size !== f.size || (row.mtime !== f.mtime && !blobHash(f.path));
  });

  const progress = new Progress(opts, waiting.length + (send ? 1 : 0), state?.pending ?? 0);
  progress.tell(true);

  let unreadable: string[];
  try {
    unreadable = await uploadFiles(opts, objects, waiting, run, progress);
    if (send) copies = await sendDatabase(opts, objects, send, copies, run, progress);
    if (nightly && nightly !== state?.lastDatabase) saveState(db, { lastDatabase: nightly, pending: progress.pending }, now());
    if (copies) run.deleted += await prune(opts, objects, copies, now());
    if (lacking.length) await bringBack(opts, objects, lacking, run);
  } finally {
    progress.tell(true);
  }
  if (unreadable.length) throw new BackupProblem({ code: "unreadable", files: unreadable.length }, unreadable[0]);
  if (prepared.copyError) throw prepared.copyError;
  return run;
}

/** The files on the disk; throws when there are none although some were backed up and nothing says this
 *  is the media folder (its disk isn't mounted). */
async function mediaHere(root: string, rows: Map<string, Row>): Promise<MediaFile[]> {
  const onDisk = await listMedia(root, (path) => rows.get(path));
  if (onDisk.length) await markMediaRoot(root);
  else if ([...rows.values()].some((r) => !r.goneSince) && !(await isMarkedMediaRoot(root))) {
    throw new BackupProblem({ code: "media_empty" }, "files were backed up from it before");
  }
  if (onDisk.some((f) => blobHash(f.path))) await markMediaRoot(join(root, FILES_DIR));
  return onDisk;
}

/** How much is still to go up, told in the state now and then. */
class Progress {
  private toldAt = 0;

  constructor(private readonly opts: RunOptions, public pending: number, private told: number) {}

  tell(force = false): void {
    if (this.pending === this.told || (!force && Date.now() - this.toldAt < PROGRESS_MS)) return;
    this.told = this.pending;
    this.toldAt = Date.now();
    saveState(this.opts.db, { pending: this.pending }, this.opts.now());
  }
}

/** Uploads what is waiting; the paths of the files that couldn't be read. */
async function uploadFiles(opts: RunOptions, objects: BackupObjects, waiting: MediaFile[], run: BackupRun, progress: Progress): Promise<string[]> {
  const unreadable: string[] = [];
  for (const file of waiting) {
    try {
      if (await upload(opts, objects, file, opts.now)) run.uploaded++;
      progress.pending--;
    } catch (err) {
      // The storage (or the worker stopping) ends the run; one bad file only itself.
      if (err instanceof S3Error || !(err instanceof Error)) throw err;
      opts.log(`${file.path}: ${err.message}`);
      unreadable.push(file.path);
    }
    progress.tell();
  }
  return unreadable;
}

/** Uploads the database copy and remembers it; the copies in the bucket from now on. */
async function sendDatabase(
  opts: RunOptions, objects: BackupObjects, send: NonNullable<Prepared["send"]>, copies: DatabaseCopy[] | null, run: BackupRun, progress: Progress,
): Promise<DatabaseCopy[]> {
  const { db, client, now } = opts;
  const { size } = await stat(send.path);
  const bytes = createReadStream(send.path, { highWaterMark: READ_BYTES });
  bytes.on("error", () => undefined); // whoever reads it hears of it; else it's gone with a failed run
  try {
    await objects.put(client, `db/${send.name}`, bytes, size);
  } finally {
    bytes.destroy();
  }
  run.database = send.name;
  progress.pending--;
  const there = [...(copies ?? await objects.databases(client)).filter((c) => c.name !== send.name), databaseCopy(send.name, now().getTime())!]
    .sort((a, b) => a.at - b.at);
  // When it was made, not when it went up: what came in between isn't in it.
  saveState(db, { databaseAt: send.madeAt, pending: progress.pending, ...(send.filesState ? { filesState: send.filesState } : {}) }, now());
  return there;
}

/** Fetches the documents and photos missing here back from the bucket, and says what stays missing. */
async function bringBack(opts: RunOptions, objects: BackupObjects, lacking: string[], run: BackupRun): Promise<void> {
  const { db, client, config, now, log } = opts;
  const away = (await looksUnmounted(opts.mediaRoot)) ? lacking.filter((p) => blobHash(p)) : [];
  const fetched = await fetchBack(
    { db, client, config, objects, mediaRoot: opts.mediaRoot, now, log, tried: opts.tried ?? new Map(), unheard: opts.unheard ?? new Set() },
    lacking.filter((p) => !away.includes(p)),
  );
  run.fetched = fetched.back;
  const missing = [...away, ...fetched.missing];
  const documents = missing.filter((p) => blobHash(p)).length;
  if (missing.length) run.problem = { code: "missing", documents, photos: missing.length - documents, unmounted: away.length > 0 };
}

/** Uploads a file and remembers it; false when it was deleted meanwhile. */
async function upload(opts: BackupRunOptions, objects: BackupObjects, file: MediaFile, now: () => Date): Promise<boolean> {
  const hash = blobHash(file.path);
  const bytes = createReadStream(join(opts.mediaRoot, file.path), { highWaterMark: READ_BYTES });
  try {
    await objects.put(opts.client, `media/${file.path}`, hash ? checked(bytes, hash) : bytes, file.size);
  } catch (err) {
    if ((err as NodeJS.ErrnoException)?.code === "ENOENT") return false;
    throw err;
  } finally {
    bytes.destroy();
  }
  const values = { size: file.size, mtime: file.mtime, uploadedAt: now(), goneSince: null };
  opts.db.insert(backupObjects).values({ path: file.path, ...values })
    .onConflictDoUpdate({ target: backupObjects.path, set: values }).run();
  return true;
}

/** Notes which files aren't here any more, and which are back. `stays`: on the disk, or a document or photo the
 *  database has (then the bucket's copy may be the last one). */
function markGone(db: Db, rows: Map<string, Row>, stays: (path: string) => boolean, now: Date): void {
  const gone = [...rows.values()].filter((r) => !r.goneSince && !stays(r.path));
  const back = [...rows.values()].filter((r) => r.goneSince && stays(r.path));
  const set = (list: Row[], goneSince: Date | null) => {
    for (let i = 0; i < list.length; i += BATCH) {
      const paths = list.slice(i, i + BATCH).map((r) => r.path);
      db.update(backupObjects).set({ goneSince }).where(inArray(backupObjects.path, paths)).run();
    }
    for (const row of list) row.goneSince = goneSince;
  };
  set(gone, now);
  set(back, null);
}

/** Compares what is remembered with what the bucket holds: forgets what isn't there (or not whole),
 *  so it goes up again, and remembers documents that are there already. What is `missing` here can't go
 *  up again: what is known of it stays, to judge the bucket's copy by. Changes `rows` too. */
async function compare(
  opts: BackupRunOptions, objects: BackupObjects, rows: Map<string, Row>, onDisk: MediaFile[], missing: (path: string) => boolean, now: Date, log: (msg: string) => void,
): Promise<void> {
  const { db, client } = opts;
  const there = new Map<string, number>();
  for await (const { key, size } of client.list(objects.mediaPrefix)) there.set(key, size);
  const whole = (path: string, size: number) =>
    there.get(objects.key(`media/${path}`)) === objects.size(`media/${path}`, size);

  const lost = [...rows.values()].filter((r) => !whole(r.path, r.size) && !missing(r.path)).map((r) => r.path);
  // The name of a document's object says what is in it; a photo is simply sent again.
  const found = onDisk.filter((f) => !rows.has(f.path) && blobHash(f.path) && whole(f.path, f.size));
  const foundRows: Row[] = found.map((f) => ({ ...f, uploadedAt: now, goneSince: null }));
  db.transaction((tx) => {
    for (let i = 0; i < lost.length; i += BATCH) {
      tx.delete(backupObjects).where(inArray(backupObjects.path, lost.slice(i, i + BATCH))).run();
    }
    for (const row of foundRows) tx.insert(backupObjects).values(row).run();
  }, { behavior: "immediate" });
  for (const path of lost) rows.delete(path);
  for (const row of foundRows) rows.set(row.path, row);
  if (lost.length) log(`${files(lost.length)} remembered as backed up, but not in the bucket`);

  if (opts.config.encryptionKey) {
    // Never deleted by itself: until the encrypted backup is complete it is the only one.
    for await (const _ of client.list("media/")) {
      log("the bucket still holds an unencrypted backup from before the encryption key was set (media/ and db/): delete it once the encrypted one is complete");
      break;
    }
  }
}

/** Deletes the nightly database copies beyond the newest `keep` and those between the nights beyond
 *  BETWEEN_KEEP, then the files gone for GONE_DAYS that no remaining copy can refer to. Returns how
 *  many objects went. */
async function prune(opts: BackupRunOptions, objects: BackupObjects, copies: DatabaseCopy[], now: Date): Promise<number> {
  const { db, client, keep } = opts;
  let deleted = 0;
  let before = now.getTime() - GONE_DAYS * DAY_MS;
  if (keep > 0) {
    const nightly = copies.filter((c) => c.nightly);
    const between = copies.filter((c) => !c.nightly);
    const old = new Set([...nightly.slice(0, -keep), ...between.slice(0, -BETWEEN_KEEP)]);
    for (const { name } of old) {
      await client.delete(objects.key(`db/${name}`));
      deleted++;
    }
    for (const copy of copies) {
      // Gone before that day (or minute) began: the copy made then doesn't know the file any more.
      if (!old.has(copy)) before = Math.min(before, (copy.nightly ? Date.parse(copy.label) : copy.at) - 1);
    }
  }
  const due = db.select().from(backupObjects).all().filter((r) => r.goneSince && r.goneSince.getTime() <= before);
  for (const row of due) {
    // Asked again for each: a file may have been added with these contents since the list was made.
    if (isReferred(db, row.path)) {
      db.update(backupObjects).set({ goneSince: null }).where(eq(backupObjects.path, row.path)).run();
      continue;
    }
    await client.delete(objects.key(`media/${row.path}`));
    // Added in this very moment it is on the disk, and goes up again: nothing remembers it as sent.
    db.delete(backupObjects).where(eq(backupObjects.path, row.path)).run();
    deleted++;
  }
  return deleted;
}

export interface S3BackupRunnerOptions {
  backupDir: string;
  /** Database copies kept. Default: the settings' `backup.keep`, read at each run. */
  keep?: number;
  /** Default: the server's settings (`backup.s3`), read at every tick: a change applies at the next one. */
  config?: () => BackupS3Config | null;
  /** For the client (tests: a fake bucket's fetch, no waiting). */
  client?: Omit<S3ClientOptions, "signal" | "now">;
  now?: () => Date;
  log?: (msg: string) => void;
}

/** Tells two settings apart without keeping a secret in it. */
function signatureOf(config: BackupS3Config | null): string {
  if (!config) return "off";
  const { secretAccessKey, encryptionKey, ...rest } = config;
  const hash = (v: string) => createHash("sha256").update(v).digest("hex").slice(0, 16);
  return JSON.stringify({ ...rest, secret: hash(secretAccessKey), key: encryptionKey ? keyId(encryptionKey) : null });
}

/** The worker's part: `tick` (once a minute) starts a run unless one is going or the last one failed
 *  too recently, WITHOUT awaiting it. Never throws; what failed is in `backup_state`. The settings are
 *  read at every tick: other ones (another bucket, key or folder) start with a full run, which compares
 *  with what that bucket holds (another encryption key: a folder of its own, objects.ts). */
export class S3BackupRunner extends JobRunner<{ abort: AbortController }> {
  private config: BackupS3Config | null = null;
  /** The settings the runner last went by ("off", "error:…", or their signature); null: none yet. */
  private signature: string | null = null;
  private readonly now: () => Date;
  private readonly log: (msg: string) => void;
  private failures = 0;
  private notBefore = 0;
  private lastFull = 0;
  private readonly tried = new Map<string, number>();
  private readonly unheard = new Set<string>();

  constructor(private readonly db: Db, private readonly opts: S3BackupRunnerOptions) {
    super();
    this.now = opts.now ?? (() => new Date());
    this.log = opts.log ?? ((m) => console.log(`[backup] ${m}`));
  }

  private get keep(): number {
    return this.opts.keep ?? serverSettings().backup.keep;
  }

  /** The settings to go by now; logs (and records) when they changed. */
  private current(): BackupS3Config | null {
    let config: BackupS3Config | null;
    let signature: string;
    let error: unknown = null;
    try {
      config = (this.opts.config ?? (() => backupConfigOf(serverSettings().backup.s3)))();
      signature = signatureOf(config);
    } catch (err) {
      config = null;
      error = err;
      signature = `error:${logMessage(err)}`;
    }
    if (signature === this.signature) return this.config;
    const before = this.signature;
    this.signature = signature;
    this.config = config;
    if (error) {
      this.fail(new BackupProblem({ code: "not_set_up" }, logMessage(error)));
      return null;
    }
    if (config) {
      // Another target: compare with what it holds, now.
      this.lastFull = 0;
      this.failures = 0;
      this.notBefore = 0;
      this.log(`to ${new URL(config.endpoint).host}, bucket ${config.bucket}${config.encryptionKey ? ", encrypted" : ", not encrypted (no encryption key)"}`);
      for (const warning of configWarnings(config)) this.log(`warning: ${warning}`);
      if (this.keep <= 0) this.log("warning: without database copies (keep 0) only the files are backed up, and can't be restored to a working server");
    } else if (before !== null) {
      this.log("turned off");
      try {
        saveState(this.db, problemColumns(null), this.now());
      } catch (e) {
        this.log(`couldn't record it: ${e instanceof Error ? e.message : String(e)}`);
      }
    }
    return config;
  }

  /** Returns whether a run was started. */
  tick(now = this.now()): boolean {
    if (this.stopped || this.running.size) return false;
    const config = this.current();
    if (!config || now.getTime() < this.notBefore) return false;
    const abort = new AbortController();
    this.running.set("backup", { abort });
    this.done.set("backup", this.run(config, abort.signal, now).finally(() => {
      this.running.delete("backup");
      this.done.delete("backup");
    }));
    return true;
  }

  private async run(config: BackupS3Config, signal: AbortSignal, started: Date): Promise<void> {
    try {
      const full = started.getTime() - this.lastFull >= DAY_MS;
      const done = await runBackup({
        db: this.db, config, full, client: new S3Client(config, { ...this.opts.client, signal, now: this.now }),
        mediaRoot: mediaRoot(), backupDir: this.opts.backupDir, keep: this.keep, now: this.now, log: this.log, tried: this.tried, unheard: this.unheard,
      });
      if (full) this.lastFull = started.getTime();
      this.failures = 0;
      this.notBefore = 0;
      this.record(done, started);
    } catch (err) {
      if (signal.aborted) return; // the worker stops; the next one goes on
      this.failures++;
      this.notBefore = this.now().getTime() + BACKOFF_MS[Math.min(this.failures, BACKOFF_MS.length) - 1];
      this.fail(err);
    }
  }

  /** What a run that went through did: the state (when there is something to say, else now and then), the log. */
  private record(done: BackupRun, started: Date): void {
    const now = this.now();
    const state = readState(this.db);
    const changed = done.uploaded || done.deleted || done.database || done.fetched;
    const told = problemColumns(done.problem);
    if (told.error && told.error !== state?.error) this.log(told.error);
    if (changed || (state?.error ?? null) !== told.error || !state?.lastAt || told.error || now.getTime() - state.lastAt.getTime() >= RENEW_MS) {
      // The run's start: what arrived while it went on waits for the next one.
      saveState(this.db, { lastAt: started, pending: 0, ...told }, now);
    }
    if (done.uploaded || done.deleted || done.database) this.log(doneText(done));
  }

  private fail(err: unknown): void {
    this.log(`failed: ${logMessage(err)}`);
    try {
      saveState(this.db, problemColumns(publicProblem(err)), this.now());
    } catch (e) {
      this.log(`couldn't record it: ${e instanceof Error ? e.message : String(e)}`);
    }
  }
}
