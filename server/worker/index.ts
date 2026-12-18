// The worker process: everything that runs in the background, apart from the HTTP server,
// so that a slow job never blocks a request. Same image as the server, started with
// `docker-entrypoint.sh worker`. Its intervals, concurrencies, hours and which modules are on are the
// server's settings (lib/settings/, Settings → Administration), looked at with every turn of the loop,
// so a change applies within seconds. Today: cleanup, the nightly backup (and the one to S3-compatible storage) and the appointment
// searches (every `advanced.apptTickSeconds`), the daily notifications (coverage), chores that are due, check-ups and vaccinations, the week ahead
// (geocoding event locations daily, the weekly digest), the assistant's chat turns, the
// recipe imports the share extension handed over, the holiday imports, the bank syncs of
// linked finance accounts and the knowledge base's documents waiting to be chunked, for their
// card or for the family's AI to read a page scan (all looked for every `advanced.assistantTickMs`, a cheap indexed query; holidays are asked for
// once a day too).
import { setTimeout as sleep } from "node:timers/promises";
import { db, sqlite } from "../lib/db/client";
import { backupDatabase, hasBackupFor } from "../lib/maintenance/backup";
import { cleanup } from "../lib/maintenance/cleanup";
import { S3BackupRunner } from "../lib/maintenance/s3/backup";
import { SearchRunner } from "../lib/appointments/runner";
import { ChatRunner } from "../lib/assistant/runner";
import { ImportRunner } from "../lib/meals/ai/import-queue";
import { defaultHolidaysEnv, HolidayRunner, requestDailyHolidaySyncs } from "../lib/calendar/holidays/sync";
import { BankSyncRunner } from "../lib/finance/bank/runner";
import { KnowledgeRunner } from "../lib/knowledge/runner";
import { KnowledgeCardRunner } from "../lib/knowledge/card-runner";
import { KnowledgeScanRunner } from "../lib/knowledge/scan-runner";
import { defaultAiEnv } from "../lib/assistant/routes";
import { migrationsApplied } from "../lib/maintenance/migrations";
import { dailyNotifications } from "../lib/notifications/daily";
import { weeklyDigests } from "../lib/digest/digest";
import { choreNotifications } from "../lib/chores/notify";
import { healthNotifications } from "../lib/health/notify";
import { FilesPushRunner } from "../lib/push/files";
import { enabledModules, moduleEnabled } from "../lib/server-info";
import { manageTimeZone, serverSettings } from "../lib/settings/current";
import { takeOverEnvironment } from "../lib/settings/env";
import { getSettings } from "../lib/settings/store";

const BACKUP_DIR = process.env.BACKUP_DIR ?? "./data/backups";

let stopping = false;
/** The holiday imports; off while the settings' holidays URL is empty. */
const holidaysEnv = defaultHolidaysEnv();
const holidays = new HolidayRunner(db, holidaysEnv);
const wake = new AbortController(); // ends the sleep between ticks on shutdown
for (const signal of ["SIGINT", "SIGTERM"] as const) {
  process.on(signal, () => {
    console.log(`[worker] ${signal}, stopping`);
    stopping = true;
    wake.abort();
  });
}

async function waitForMigrations(): Promise<void> {
  while (!stopping && !migrationsApplied(sqlite, "./drizzle")) {
    console.log("[worker] waiting for the server to apply migrations");
    await sleep(5000);
  }
}

async function tick(now: Date): Promise<void> {
  const removed = cleanup(db, now);
  if (Object.values(removed).some((n) => n > 0)) {
    console.log("[worker] cleanup", removed);
  }
  const { keep, hour } = serverSettings().backup;
  if (keep > 0 && now.getHours() >= hour && !hasBackupFor(BACKUP_DIR, now)) {
    const { file, removed: old } = await backupDatabase(sqlite, BACKUP_DIR, now, keep);
    console.log(`[worker] backup written to ${file}${old.length ? `, removed ${old.join(", ")}` : ""}`);
  }
  // Uncovered days in the next two weeks (phase 7).
  await dailyNotifications(db, now);
  // Chores that are due now, to their subscribers' devices (off with the module).
  if (moduleEnabled("chores")) await choreNotifications(db, now);
  // Check-ups and vaccinations whose window opens or closes, to the editors' devices.
  if (moduleEnabled("health")) await healthNotifications(db, now);
  // The week ahead (phase 11): places geocoded daily, the digest on the settings' weekday from their hour.
  await weeklyDigests(db, now);
  // Public and school holidays (the settings' holidays URL): every family that imports them, once a day.
  if (holidaysEnv.source) requestDailyHolidaySyncs(db, now);
}

async function main(): Promise<void> {
  await waitForMigrations();
  // Settings from the environment of before are taken over once (the server does it too, whichever
  // comes first; it also warns about the ones still set).
  takeOverEnvironment(db, { warn: null });
  getSettings(db, { force: true });
  manageTimeZone();
  console.log(`[worker] started, tick every ${serverSettings().advanced.workerTickSeconds}s, backups in ${BACKUP_DIR} (keep ${serverSettings().backup.keep})`);
  let modules = enabledModules().join(", ");
  console.log(`[worker] modules: ${modules}`);
  // Appointment searches run on their own, faster loop; runs are started, not awaited.
  const searches = new SearchRunner(db);
  let searchesStarted = false;
  // Assistant turns: claimed through the database, run without awaiting.
  const aiEnv = defaultAiEnv(db);
  const chats = new ChatRunner(aiEnv);
  // Recipe imports in the background (meals + assistant), started like the turns.
  const imports = new ImportRunner(db);
  // Bank syncs (finance): started like the turns, never run twice.
  const bankSyncs = new BankSyncRunner(db);
  // The knowledge base's uploaded documents, chunked for the search (phase 12).
  const knowledge = new KnowledgeRunner(db);
  // Their cards, with the family's AI (only where it is set up; off with the assistant).
  const cards = new KnowledgeCardRunner(aiEnv);
  // Page scans the app sent, read by the family's AI (likewise).
  const scans = new KnowledgeScanRunner(aiEnv);
  // Changed files, told to the app's File Provider extensions (phase 14).
  const filesPush = new FilesPushRunner(db);
  // The backup to S3-compatible storage (the settings' `backup.s3`; does nothing without them): looked
  // for with every slow tick, after the nightly copy, and run without awaiting.
  const s3Backup = new S3BackupRunner(db, { backupDir: BACKUP_DIR });
  let lastTick = 0;
  let lastSearches = 0;
  while (!stopping) {
    const now = new Date();
    // A look whether the administrators changed something (at most every few seconds).
    let advanced = serverSettings().advanced;
    try {
      advanced = getSettings(db).advanced;
    } catch (e) {
      console.error("[worker] the settings can't be read:", e);
    }
    const nowModules = enabledModules().join(", ");
    if (nowModules !== modules) console.log(`[worker] modules: ${(modules = nowModules)}`);
    // Modules turned off have no background work (what runs goes to its end).
    const runSearches = moduleEnabled("appointments");
    const runChats = moduleEnabled("assistant");
    const runKnowledge = moduleEnabled("knowledge");
    if (runChats) chats.tick(now);
    if (moduleEnabled("meals") && runChats) imports.tick(now);
    holidays.tick(now);
    if (moduleEnabled("finance")) bankSyncs.tick(now);
    if (runKnowledge) knowledge.tick(now);
    if (runKnowledge && runChats) cards.tick(now);
    if (runKnowledge && runChats) scans.tick(now);
    if (runKnowledge) filesPush.tick(now);
    if (runSearches && !searchesStarted) {
      searchesStarted = true;
      searches.start(now);
    }
    // How often due appointment searches are picked up ("Run now" waits at most this long).
    if (runSearches && now.getTime() - lastSearches >= advanced.apptTickSeconds * 1000) {
      lastSearches = now.getTime();
      searches.tick(now);
    }
    if (now.getTime() - lastTick >= advanced.workerTickSeconds * 1000) {
      lastTick = now.getTime();
      try {
        await tick(now);
      } catch (e) {
        console.error("[worker] tick failed:", e);
      }
      s3Backup.tick(new Date());
    }
    // How often chats that wait for a turn are looked for (a message waits at most this long).
    await sleep(advanced.assistantTickMs, undefined, { signal: wake.signal }).catch(() => undefined);
  }
  await Promise.all([
    searches.stop(5000), chats.stop(5000), imports.stop(5000), holidays.stop(5000), bankSyncs.stop(5000),
    knowledge.stop(5000), cards.stop(5000), scans.stop(5000), filesPush.stop(5000),
    s3Backup.stop(5000),
  ]);
  sqlite.close();
}

void main();
