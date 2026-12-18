// The settings this process goes by, for code that has no database at hand (moduleEnabled(), the
// relay's address, a runner's concurrency …): the last ones lib/settings/store.ts loaded. The server
// loads them before each request (at most every few seconds a look whether they changed), the worker
// with each turn of its loop, so a change in the app applies within seconds, in both processes.

import { copySettings, DEFAULT_SETTINGS, type DeepPartial, type ServerSettings, settingsWith } from "./schema";

let current: ServerSettings = copySettings(DEFAULT_SETTINGS);
let override: ServerSettings | null = null;
let managesTimeZone = false;

/** The settings in effect. Don't change the object: it is shared. */
export function serverSettings(): ServerSettings {
  return override ?? current;
}

/** Called by the store when it loaded (or saved) settings. */
export function useSettings(settings: ServerSettings): void {
  if (settings === current) return;
  current = settings;
  if (managesTimeZone) applyTimeZone(settings.timeZone);
}

/** Tests only: these settings (the defaults with `patch`), whatever the database says, until
 *  `overrideSettings(null)` or resetSettings(). */
export function overrideSettings(patch: DeepPartial<ServerSettings> | null): void {
  override = patch === null ? null : settingsWith(patch);
}

/** The server and the worker set the process's time zone (TZ) from the settings, now and on every
 *  change: the job hours, the chores' parts of the day and the local days follow it. */
export function manageTimeZone(on = true): void {
  managesTimeZone = on;
  if (on) applyTimeZone(current.timeZone);
}

function applyTimeZone(zone: string): void {
  if (process.env.TZ === zone) return;
  // Node notices the assignment: Date's local time follows at once.
  process.env.TZ = zone;
  console.log(`[settings] time zone ${zone}`);
}
