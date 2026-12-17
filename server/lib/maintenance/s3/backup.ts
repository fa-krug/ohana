// The backup to S3-compatible storage (BACKUP_S3_*), run by the worker. Incremental: one run
// uploads the files of MEDIA_ROOT the bucket doesn't have yet and then the newest nightly database
// copy. That copy is chosen before the files are listed and goes up after them, so whatever a
// database copy in the bucket refers to is there too.
//
// `backup_objects` remembers what was uploaded, so a run without anything new costs a look at the
// folder and no request. It is only a memory: a full run (after a start, with every new database copy,
// else once a day) compares it with what the bucket really holds, so another bucket, another key or an
// object deleted there is noticed and made good.
//
// Nothing is deleted in a hurry: a file that is gone here stays in the bucket for GONE_DAYS, and
// longer while a database copy there may still refer to it. A media folder that is suddenly empty (a
// disk that isn't mounted) is an error, not thousands of files gone.

import { createReadStream } from "node:fs";
import { stat } from "node:fs/promises";
import { join } from "node:path";
import { eq, inArray } from "drizzle-orm";
import type { Db } from "@/lib/db";
import { backupObjects, backupState } from "@/lib/db/schema";
import { BACKUP_NAME, newestBackup } from "@/lib/maintenance/backup";
import { mediaRoot } from "@/lib/meals/images/config";
import { JobRunner } from "@/lib/settle";
import { type S3ClientOptions, S3Client, S3Error } from "./client";
import { type BackupS3Config, backupConfig, configWarnings } from "./config";
import { isMarkedMediaRoot, listMedia, markMediaRoot, type MediaFile } from "./media";
import { BackupObjects, blobHash, checked } from "./objects";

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
const MAX_ERROR = 300;
/** Rows per statement (SQLite's limit on bound variables). */
const BATCH = 400;

type Row = typeof backupObjects.$inferSelect;

export interface BackupRun {
  uploaded: number;
  /** The database copy uploaded by this run, or null. */
  database: string | null;
  /** Objects deleted: files gone for long, and old database copies. */
  deleted: number;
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

const files = (n: number) => `${n} ${n === 1 ? "file" : "files"}`;

const readState = (db: Db) => db.select().from(backupState).where(eq(backupState.id, 1)).get();

/** One run. Throws when the storage can't be used (then the database copy didn't go up either), or at
 *  its end when some files couldn't be read; what went up is remembered either way. */
export async function runBackup(opts: BackupRunOptions): Promise<BackupRun> {
  const { db, client, config, keep } = opts;
  const now = opts.now ?? (() => new Date());
  const log = opts.log ?? (() => {});
  const objects = new BackupObjects(config);
  const run: BackupRun = { uploaded: 0, database: null, deleted: 0 };
  const state = readState(db);

  // Chosen first: the files it refers to are on the disk by now, so they're in the list below.
  const copy = keep > 0 ? newestBackup(opts.backupDir) : null;
  const full = opts.full || (copy !== null && copy !== state?.lastDatabase);

  const rows = new Map<string, Row>(db.select().from(backupObjects).all().map((r) => [r.path, r]));
  const onDisk = await listMedia(opts.mediaRoot, (path) => rows.get(path));
  if (onDisk.length) await markMediaRoot(opts.mediaRoot);
  else if ([...rows.values()].some((r) => !r.goneSince) && !(await isMarkedMediaRoot(opts.mediaRoot))) {
    throw new Error("The media folder is empty although files were backed up: is its disk mounted?");
  }

  let copies: string[] | null = null;
  if (full) {
    await compare(opts, objects, rows, onDisk, now(), log);
    copies = await objects.databases(client);
  }

  const here = new Map(onDisk.map((f) => [f.path, f]));
  markGone(db, rows, here, now());
  const waiting = onDisk.filter((f) => {
    const row = rows.get(f.path);
    return !row || row.size !== f.size || (row.mtime !== f.mtime && !blobHash(f.path));
  });

  // A copy of that name in the bucket is never replaced: on the day of a restore it is the good one.
  const copyWaits = copy !== null && (copies ? !copies.includes(copy) : false);
  let pending = waiting.length + (copyWaits ? 1 : 0);
  let told = state?.pending ?? 0;
  let toldAt = 0;
  const progress = (force = false) => {
    if (pending === told || (!force && Date.now() - toldAt < PROGRESS_MS)) return;
    told = pending;
    toldAt = Date.now();
    saveState(db, { pending }, now());
  };
  progress(true);

  const unreadable: string[] = [];
  try {
    for (const file of waiting) {
      try {
        if (await upload(opts, objects, file, now)) run.uploaded++;
        pending--;
      } catch (err) {
        // The storage (or the worker stopping) ends the run; one bad file only itself.
        if (err instanceof S3Error || !(err instanceof Error)) throw err;
        log(`${file.path}: ${err.message}`);
        unreadable.push(`${file.path}: ${err.message}`);
      }
      progress();
    }

    if (copy && copyWaits) {
      const path = join(opts.backupDir, copy);
      const { size } = await stat(path);
      await objects.put(client, `db/${copy}`, createReadStream(path, { highWaterMark: READ_BYTES }), size);
      run.database = copy;
      pending--;
      copies = [...(copies ?? []), copy].sort();
    }
    if (copy && copy !== state?.lastDatabase) saveState(db, { lastDatabase: copy, pending }, now());
    if (copies) run.deleted += await prune(opts, objects, copies, now());
  } finally {
    progress(true);
  }
  if (unreadable.length) {
    throw new Error(
      `${files(unreadable.length)} couldn't be backed up: ${unreadable[0]}`,
    );
  }
  return run;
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

/** Notes which files aren't here any more, and which are back. */
function markGone(db: Db, rows: Map<string, Row>, here: Map<string, MediaFile>, now: Date): void {
  const gone = [...rows.values()].filter((r) => !r.goneSince && !here.has(r.path));
  const back = [...rows.values()].filter((r) => r.goneSince && here.has(r.path));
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
 *  so it goes up again, and remembers documents that are there already. Changes `rows` too. */
async function compare(
  opts: BackupRunOptions, objects: BackupObjects, rows: Map<string, Row>, onDisk: MediaFile[], now: Date, log: (msg: string) => void,
): Promise<void> {
  const { db, client } = opts;
  const there = new Map<string, number>();
  for await (const { key, size } of client.list(objects.mediaPrefix)) there.set(key, size);
  const whole = (path: string, size: number) =>
    there.get(objects.key(`media/${path}`)) === objects.size(`media/${path}`, size);

  const lost = [...rows.values()].filter((r) => !whole(r.path, r.size)).map((r) => r.path);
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
      log("the bucket still holds an unencrypted backup from before BACKUP_S3_ENCRYPTION_KEY was set (media/ and db/): delete it once the encrypted one is complete");
      break;
    }
  }
}

/** Deletes the database copies beyond the newest `keep`, then the files gone for GONE_DAYS that no
 *  remaining copy can refer to. Returns how many objects went. */
async function prune(opts: BackupRunOptions, objects: BackupObjects, copies: string[], now: Date): Promise<number> {
  const { db, client, keep } = opts;
  let deleted = 0;
  let before = now.getTime() - GONE_DAYS * DAY_MS;
  if (keep > 0) {
    for (const name of copies.slice(0, -keep)) {
      await client.delete(objects.key(`db/${name}`));
      deleted++;
    }
    const oldest = BACKUP_NAME.exec(copies.slice(-keep)[0] ?? "")?.[1];
    // Gone before that day began: the copy made on it doesn't know the file any more.
    if (oldest) before = Math.min(before, Date.parse(oldest) - 1);
  }
  const due = db.select().from(backupObjects).all().filter((r) => r.goneSince && r.goneSince.getTime() <= before);
  for (const row of due) {
    await client.delete(objects.key(`media/${row.path}`));
    db.delete(backupObjects).where(eq(backupObjects.path, row.path)).run();
    deleted++;
  }
  return deleted;
}

export interface S3BackupRunnerOptions {
  backupDir: string;
  keep: number;
  /** Default: from the environment. */
  config?: () => BackupS3Config | null;
  /** For the client (tests: a fake bucket's fetch, no waiting). */
  client?: Omit<S3ClientOptions, "signal" | "now">;
  now?: () => Date;
  log?: (msg: string) => void;
}

/** The worker's part: `tick` (once a minute) starts a run unless one is going or the last one failed
 *  too recently, WITHOUT awaiting it. Never throws; what failed is in `backup_state`. */
export class S3BackupRunner extends JobRunner<{ abort: AbortController }> {
  private readonly config: BackupS3Config | null = null;
  private readonly now: () => Date;
  private readonly log: (msg: string) => void;
  private failures = 0;
  private notBefore = 0;
  private lastFull = 0;

  constructor(private readonly db: Db, private readonly opts: S3BackupRunnerOptions) {
    super();
    this.now = opts.now ?? (() => new Date());
    this.log = opts.log ?? ((m) => console.log(`[backup] ${m}`));
    try {
      this.config = (opts.config ?? backupConfig)();
      if (this.config) {
        this.log(`to ${new URL(this.config.endpoint).host}, bucket ${this.config.bucket}${this.config.encryptionKey ? ", encrypted" : ", not encrypted (BACKUP_S3_ENCRYPTION_KEY)"}`);
        for (const warning of configWarnings(this.config)) this.log(`warning: ${warning}`);
        if (opts.keep <= 0) this.log("warning: without database copies (BACKUP_KEEP=0) only the files are backed up, and can't be restored to a working server");
      }
    } catch (err) {
      this.fail(err);
    }
  }

  /** Returns whether a run was started. */
  tick(now = this.now()): boolean {
    if (!this.config || this.stopped || this.running.size || now.getTime() < this.notBefore) return false;
    const config = this.config;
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
        mediaRoot: mediaRoot(), backupDir: this.opts.backupDir, keep: this.opts.keep, now: this.now, log: this.log,
      });
      if (full) this.lastFull = started.getTime();
      this.failures = 0;
      this.notBefore = 0;
      const now = this.now();
      const state = readState(this.db);
      const changed = done.uploaded || done.deleted || done.database;
      if (changed || state?.error || !state?.lastAt || now.getTime() - state.lastAt.getTime() >= RENEW_MS) {
        saveState(this.db, { lastAt: now, pending: 0, error: null }, now);
      }
      if (changed) {
        this.log(`${files(done.uploaded)}${done.database ? ` and ${done.database}` : ""} uploaded${done.deleted ? `, ${done.deleted} old objects deleted` : ""}`);
      }
    } catch (err) {
      if (signal.aborted) return; // the worker stops; the next one goes on
      this.failures++;
      this.notBefore = this.now().getTime() + BACKOFF_MS[Math.min(this.failures, BACKOFF_MS.length) - 1];
      this.fail(err);
    }
  }

  private fail(err: unknown): void {
    const message = err instanceof Error && err.message ? err.message : "The backup failed";
    this.log(`failed: ${message}`);
    try {
      saveState(this.db, { error: message.length > MAX_ERROR ? `${message.slice(0, MAX_ERROR - 1)}…` : message }, this.now());
    } catch (e) {
      this.log(`couldn't record it: ${e instanceof Error ? e.message : String(e)}`);
    }
  }
}
