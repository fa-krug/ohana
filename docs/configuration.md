# Configuration reference

Ohana keeps only its secrets and what the server needs before it can open its database in the
**environment**. Everything else is a **server setting** that administrators change in the app,
*Settings → Administration* (*Verwaltung*), and that applies within seconds, in the server and the
worker, without a restart.

## Environment

With the provided `docker-compose.yml` these go into `.env` next to it
([.env.example](../.env.example)); both containers read the same file. Only `APP_URL` and
`AUTH_SECRET` are required. Developers running from source use `server/.env`
([server/.env.example](../server/.env.example)), where the defaults marked *(source)* apply.

| Variable | Default | |
| --- | --- | --- |
| `APP_URL` | — | **Required.** The public address with scheme, e.g. `https://ohana.example.com`. Used for links in invites, setup links and notifications; passkeys are bound to its host; cookies are `Secure` when it starts with `https://`. |
| `AUTH_SECRET` | — | **Required.** A long random secret (`openssl rand -hex 32`). Signs the sign-in cookies and, unless `ENCRYPTION_KEY` is set, keys the encryption of stored secrets. The server refuses to start without it in production. **Don't change it**: stored AI keys, notification tokens and the backup's keys would become unreadable. |
| `ENCRYPTION_KEY` | derived from `AUTH_SECRET` | A separate key for secrets at rest (32 random bytes, base64: `openssl rand -base64 32`). Changing it makes the stored secrets unreadable. |
| `WEBAUTHN_RP_ID` | `APP_URL`'s host | Only to allow more than one domain for passkeys (comma list), e.g. an old domain during a move. |
| `WEBAUTHN_ORIGIN` | `APP_URL`'s origin | The same for origins (comma list). |
| `PORT` | `8000` (image), `3000` (source) | The port the server listens on. |
| `HOST` | `0.0.0.0` | The address the server listens on. |
| `DATABASE_FILE` | `/app/data/ohana.db` (image), `./data/ohana.db` (source) | The SQLite database. |
| `MEDIA_ROOT` | `/app/data/media` (image), `./data/media` (source) | The families' documents, recipe and member photos. |
| `BACKUP_DIR` | `/app/data/backups` (image), `./data/backups` (source) | Where the nightly database copies go. |
| `NODE_ENV` | `production` (image) | |
| `TZ` | `Europe/Berlin` (compose) | The container's time zone: the server's until an administrator picks another one in the app. |

Read by `docker-compose.yml` itself, not by Ohana:

| Variable | Default | |
| --- | --- | --- |
| `OHANA_VERSION` | `latest` | The image tag to run; `sha-<commit>` pins one version. See [Updating](/self-hosting#updating). |
| `OHANA_PORT` | `8000` | The host port the `ohana` container is published on. |

## Server settings, in the app

*Settings → Administration* in the app, for administrators (the API:
`GET`/`PATCH /api/v1/admin/settings`, see the [API reference](/api-reference)).

| Setting | Default | |
| --- | --- | --- |
| **Modules** | all on | Modules turned off: finance, meals, appointments, chores, assistant, knowledge, health. The calendar is always on. A turned-off module's data stays. See [Modules](/self-hosting#modules). |
| **Time zone** | the container's `TZ` | Of the daily jobs (backups, notifications) and of when chores are due. |
| **Backup** · copies kept | `14` | Nightly database copies kept (in the S3-compatible storage too). `0`: none are made. |
| **Backup** · hour | `3` | From which hour (server time) the night's copy is made. |
| **Backup** · S3-compatible storage | off | Endpoint, region (`us-east-1`; Cloudflare R2: `auto`), bucket, prefix (a folder in the bucket, one per server), path style (on), access key ID and secret, encryption key (32 random bytes, base64). *Test Connection* tries them before they are saved. The secret and the key are stored encrypted and never shown again. See [Backup to S3-compatible storage](/self-hosting#backup-to-s3-compatible-storage). |
| **Notifications** · hour | `7` | From this hour: days nobody covers in the next two weeks, check-ups and vaccinations. |
| **Notifications** · week ahead | Sunday, `18` | The day and the hour (server time) the weekly digest goes out. |
| **Notifications** · look up event locations | on | Off: the worker doesn't send event locations to Photon (photon.komoot.io); the week ahead's travel checks then only compare the locations' text. |
| **Services** · push relay | `https://ohana-push.fa-krug.de` | For notifications to the app and for telling Finder and the Files app of changed files; empty turns both off. See [Notifications to the app](/self-hosting#notifications-in-the-app). |
| **Services** · holidays | `https://openholidaysapi.org` | Where public and school holidays come from (only a country and a region code are sent); empty turns the import off. See [Holidays](/self-hosting#holidays). |
| **Services** · private AI endpoints | off | On: the families' AI endpoint may be on a private network (Ollama, LM Studio). Web pages the assistant reads stay limited to public addresses. |
| **Passkeys** · name | `Ohana` | The name passkey dialogs show. |
| **Advanced** | | The worker's tuning: housekeeping every `60` s; chats, recipe imports and bank syncs looked for every `1000` ms; at once: `4` answers, `2` recipe imports, `4` bank syncs, `2` documents chunked, `1` card and `1` page scan by the family's AI, `2` appointment searches; due searches picked up every `15` s; `30` s per request to Doctolib, jameda and notification services; a dead worker's search free again after `30` minutes; run history kept `30` days; `15` % jitter on interval schedules; `5` practices in parallel; Doctolib profiles cached `7` days; the "assistant finished" notification only after answers that took `30` s or more. |

### Moving from environment variables

Before, these were environment variables: `DISABLED_MODULES`, `BACKUP_KEEP`, `BACKUP_HOUR`,
`BACKUP_S3_ENDPOINT`, `_BUCKET`, `_REGION`, `_PREFIX`, `_ACCESS_KEY_ID`, `_SECRET_ACCESS_KEY`,
`_PATH_STYLE`, `_ENCRYPTION_KEY`, `PUSH_RELAY_URL`, `NOTIFY_HOUR`, `DIGEST_WEEKDAY`, `DIGEST_HOUR`,
`DIGEST_GEOCODE`, `HOLIDAYS_URL`, `AI_ALLOW_PRIVATE_ENDPOINT`, `WEBAUTHN_RP_NAME`,
`WORKER_TICK_SECONDS`, `ASSISTANT_TICK_MS`, `ASSISTANT_MAX_CONCURRENT`,
`ASSISTANT_NOTIFY_AFTER_SECONDS`, `IMPORT_MAX_CONCURRENT`, `BANK_SYNC_MAX_CONCURRENT`,
`KNOWLEDGE_MAX_CONCURRENT`, `KNOWLEDGE_CARD_CONCURRENT`, `KNOWLEDGE_SCAN_CONCURRENT`,
`APPT_TICK_SECONDS`, `APPT_MAX_CONCURRENT`, `APPT_REQUEST_TIMEOUT_SECONDS`, `APPT_RUN_LEASE_MINUTES`,
`APPT_RUN_RETENTION_DAYS`, `SCHEDULE_JITTER_PERCENT`, `DOCTOLIB_CONCURRENCY`, `PROFILE_CACHE_TTL_DAYS`.
At the first start of a server that has them, each one that isn't the default is taken over into the
settings once (secrets encrypted) and the log says so; from then on the environment's value is
ignored. While one is still set, the log says so at every start: a warning when its value isn't the
setting in effect (the app's value counts), a note when it is. Take them out of `.env` and the
compose file. Only
`restore-s3` still reads `BACKUP_S3_*`, because the settings are in the database it restores.

## Per family, in the app

Some things aren't server settings but are set by each family's editors in the app: the AI
endpoint, model and keys (*Settings → Assistant*), notification channels and which events they
get (*Settings → Household → Notifications*), the home address (distances to practices), the
currency and the CSV formats of the finances, and the bank connections of finance accounts
(comdirect's API credentials, login and PIN). Keys, tokens and bank logins are stored encrypted
and never sent back to the app.
