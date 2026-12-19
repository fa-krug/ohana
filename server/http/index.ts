// The server process (`docker-entrypoint.sh web`, `npm run dev`): serves http/app.ts on PORT.
import { serve } from "@hono/node-server";
import { dirname, join } from "node:path";
import { db, getDbPath, sqlite } from "../lib/db/client";
import { enabledModules, serverVersion } from "../lib/server-info";
import { manageTimeZone } from "../lib/settings/current";
import { takeOverEnvironment } from "../lib/settings/env";
import { getSettings } from "../lib/settings/store";
import { flattenFolders } from "../lib/knowledge/files/flatten";
import { FILES_STATE_FILE, checkFilesState, rememberFilesState } from "../lib/knowledge/files/watermark";
import { createApp } from "./app";

const port = Number(process.env.PORT ?? 3000);
const hostname = process.env.HOST ?? "0.0.0.0";

/** How long a request may take to arrive: a file of 100 MB over a slow line takes longer than
 *  Node's five minutes. (Its headers still have to be there within a minute.) */
const REQUEST_TIMEOUT_MS = 30 * 60 * 1000;

// Whether an older copy of the database was put in place since the last start, and from then on how
// far it is (lib/knowledge/files/watermark.ts). Never a reason not to start.
const FILES_STATE_MS = 10_000;
const filesState = getDbPath() === ":memory:" ? null : join(dirname(getDbPath()), FILES_STATE_FILE);
const noteFilesState = (note: (d: typeof db, file: string) => unknown) => {
  try {
    if (filesState) note(db, filesState);
  } catch (err) {
    console.error("[files] the state of the files can't be noted:", err);
  }
};
// The settings live in the database (Settings → Administration); environment variables of settings
// from before are taken over once (lib/settings/env.ts). The time zone follows them.
try {
  takeOverEnvironment(db);
  getSettings(db, { force: true });
} catch (err) {
  console.error("[settings] can't be read (are the migrations applied?):", err);
}
manageTimeZone();

noteFilesState(checkFilesState);
// Folders aren't used any more: a database from before has its files flattened (folders → tags,
// lib/knowledge/files/flatten.ts). After the check above, which compares the epochs with the ones
// noted at the last stop: the new epochs flattening gives would look like an older database put in
// place. Then noted at once, so a stop before the next note doesn't make the next start think so.
try {
  for (const { familyId, files, folders } of flattenFolders(db, new Date())) {
    console.log(`[files] family ${familyId}: ${folders} folders became tags, ${files} files moved to the top; the apps read the files anew`);
  }
} catch (err) {
  console.error("[files] the folders can't be made tags (tried again at the next start):", err);
}
noteFilesState(rememberFilesState);
setInterval(() => noteFilesState(rememberFilesState), FILES_STATE_MS).unref();

const server = serve({ fetch: createApp({ db }).fetch, port, hostname, serverOptions: { requestTimeout: REQUEST_TIMEOUT_MS } }, (info) => {
  console.log(`[http] Ohana ${serverVersion()} listening on ${hostname}:${info.port} (modules: ${enabledModules().join(", ")})`);
});

for (const signal of ["SIGINT", "SIGTERM"] as const) {
  process.on(signal, () => {
    console.log(`[http] ${signal}, stopping`);
    noteFilesState(rememberFilesState);
    server.close(() => {
      noteFilesState(rememberFilesState);
      sqlite.close();
      process.exit(0);
    });
    // Streams (assistant, recipe generation) may hold connections open: don't wait forever.
    setTimeout(() => process.exit(0), 5000).unref();
  });
}
