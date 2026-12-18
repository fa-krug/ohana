// The server's settings in the app's administration (Settings → Administration), under
// /api/v1/admin/... (administrators only, like the rest of it; agent tokens never):
//
// GET   /admin/settings                 → {settings, defaults} (PublicSettings: no secret, whether there is one)
// PATCH /admin/settings {…deep partial…, backup.s3.secretAccessKey?, backup.s3.encryptionKey?,
//                        confirmEncryptionKeyChange?}  → {settings}
//       400 naming each wrong field ({error, fields: {key: message}}), 409 to change or remove the
//       encryption key without confirmEncryptionKeyChange: true.
// POST  /admin/settings/backup/test {backup?: {s3?: …unsaved…}}  → {ok, problem}
// GET   /admin/backup                   → the backup's state (GET /knowledge/status's `backup`)

import type { AppRoutes } from "@/lib/api/app-router";
import { json } from "@/lib/api/http";
import { testBackupConnection } from "@/lib/maintenance/s3/check";
import { backupConfigOf } from "@/lib/maintenance/s3/config";
import type { S3ClientOptions } from "@/lib/maintenance/s3/client";
import { backupStatus } from "@/lib/maintenance/s3/status";
import { DEFAULT_SETTINGS, getPath, type ServerSettings, setPath } from "@/lib/settings/schema";
import { checkPatch, getSettings, publicSettings, saveSettings, SettingsError } from "@/lib/settings/store";

export interface SettingsRoutesEnv {
  /** The connection test's client (tests: the fake bucket). */
  s3Client?: Omit<S3ClientOptions, "signal">;
}

export function settingsRoutes(env: SettingsRoutesEnv = {}): AppRoutes {
  return [
    [
      ["settings"],
      {
        GET: (c) => ({ settings: publicSettings(getSettings(c.db, { force: true })), defaults: publicSettings(DEFAULT_SETTINGS) }),
        PATCH: async (c) => {
          const body = await c.body();
          try {
            const saved = saveSettings(c.db, body, {
              by: c.user.id,
              now: c.now,
              confirmEncryptionKeyChange: body.confirmEncryptionKeyChange === true,
            });
            return { settings: publicSettings(saved) };
          } catch (err) {
            if (err instanceof SettingsError) return json({ error: err.message, fields: err.fields }, 400);
            throw err;
          }
        },
      },
    ],
    [
      ["settings", "backup", "test"],
      {
        POST: async (c) => {
          const body = await c.body();
          const stored = getSettings(c.db, { force: true });
          const s3 = structuredClone(stored.backup.s3) as unknown as Record<string, unknown>;
          const given = getPath(body, "backup.s3");
          if (given !== undefined) {
            let values: Map<string, unknown>;
            try {
              values = checkPatch({ backup: { s3: given } });
            } catch (err) {
              if (err instanceof SettingsError) return json({ error: err.message, fields: err.fields }, 400);
              throw err;
            }
            for (const [key, value] of values) {
              const name = key.slice("backup.s3.".length);
              // A secret not given (or blank) is the stored one.
              if ((name === "secretAccessKey" || name === "encryptionKey") && value === null) continue;
              setPath(s3, name, value);
            }
          }
          let config;
          try {
            config = backupConfigOf(s3 as unknown as ServerSettings["backup"]["s3"]);
          } catch (err) {
            const message = err instanceof Error ? err.message : String(err);
            return json({ error: message, fields: { "backup.s3": message } }, 400);
          }
          if (!config) return json({ error: "The backup's storage isn't set up", fields: { "backup.s3": "isn't set up" } }, 400);
          return testBackupConnection(config, { client: env.s3Client });
        },
      },
    ],
    [["backup"], { GET: (c) => backupStatus(c.db) }],
  ];
}
