# Configuration reference

Ohana is configured with environment variables. With the provided `docker-compose.yml` they go
into `.env` next to it ([.env.example](../.env.example)); both containers read the same file.
Only `APP_URL` and `AUTH_SECRET` are required. Developers running from source use
`server/.env` ([server/.env.example](../server/.env.example)), where the defaults below marked
*(source)* apply.

## Required

| Variable | Default | |
| --- | --- | --- |
| `APP_URL` | — | The public address with scheme, e.g. `https://ohana.example.com`. Used for links in invites, setup links and notifications; passkeys are bound to its host; cookies are `Secure` when it starts with `https://`. |
| `AUTH_SECRET` | — | A long random secret (`openssl rand -hex 32`). Signs the sign-in cookies and, unless `ENCRYPTION_KEY` is set, keys the encryption of stored secrets. The server refuses to start without it in production. **Don't change it**: stored AI keys and notification tokens would become unreadable. |

## Server

| Variable | Default | |
| --- | --- | --- |
| `ENCRYPTION_KEY` | derived from `AUTH_SECRET` | A separate key for secrets at rest (32 random bytes, base64: `openssl rand -base64 32`). Changing it makes the stored secrets unreadable. |
| `DISABLED_MODULES` | none | Modules turned off, comma list: `finance`, `meals`, `appointments`, `chores`, `assistant`, `knowledge`, `health`. The calendar is always on. See [Modules](/self-hosting#modules). |
| `PORT` | `8000` (image), `3000` (source) | The port the server listens on. |
| `HOST` | `0.0.0.0` | The address the server listens on. |
| `DATABASE_FILE` | `/app/data/ohana.db` (image), `./data/ohana.db` (source) | The SQLite database. |
| `MEDIA_ROOT` | `/app/data/media` (image), `./data/media` (source) | The families' documents, recipe and member photos. |
| `TZ` | `Europe/Berlin` (compose) | Time zone of the daily jobs (backups, notifications) and of when chores are due. |

## Passkeys

| Variable | Default | |
| --- | --- | --- |
| `WEBAUTHN_RP_NAME` | `Ohana` | The name passkey dialogs show. |
| `WEBAUTHN_RP_ID` | `APP_URL`'s host | Only to allow more than one domain (comma list), e.g. an old domain during a move. |
| `WEBAUTHN_ORIGIN` | `APP_URL`'s origin | The same for origins (comma list). |

## Backups

| Variable | Default | |
| --- | --- | --- |
| `BACKUP_DIR` | `/app/data/backups` (image) | Where the nightly database copies go. |
| `BACKUP_KEEP` | `14` | How many to keep (in the S3-compatible storage too). `0`: none are made. |
| `BACKUP_HOUR` | `3` | From which hour (server time) the night's backup is made. |
| `WORKER_TICK_SECONDS` | `60` | How often the worker's housekeeping (cleanup, backup, daily notifications) runs. |

The backup to S3-compatible storage, off while none of these is set
([setup and restore](/self-hosting#backup-to-s3-compatible-storage)):

| Variable | Default | |
| --- | --- | --- |
| `BACKUP_S3_ENDPOINT` | none | The service's address, e.g. `https://s3.eu-central-1.amazonaws.com`. |
| `BACKUP_S3_BUCKET` | none | The bucket. |
| `BACKUP_S3_REGION` | `us-east-1` | The bucket's region (Cloudflare R2: `auto`). |
| `BACKUP_S3_PREFIX` | none | A folder in the bucket, e.g. `ohana`. Every server needs its own. |
| `BACKUP_S3_ACCESS_KEY_ID`, `BACKUP_S3_SECRET_ACCESS_KEY` | none | A key that may list, read, write and delete in the bucket. |
| `BACKUP_S3_PATH_STYLE` | `true` | `false`: `https://bucket.host/…` instead of `https://host/bucket/…`. |
| `BACKUP_S3_ENCRYPTION_KEY` | none | Encrypts everything before it leaves the server: 32 random bytes, `openssl rand -base64 32`. **Keep a copy elsewhere**: without it the backup can't be restored. |

## Notifications

| Variable | Default | |
| --- | --- | --- |
| `PUSH_RELAY_URL` | `https://ohana-push.fa-krug.de` | The push relay for notifications to the app and for telling Finder and the Files app of changed files; empty turns both off (changed files then show within about 15 minutes while the app runs). See [Notifications to the app](/self-hosting#notifications-in-the-app). |
| `NOTIFY_HOUR` | `7` | From this hour: days nobody covers in the next two weeks. |
| `DIGEST_WEEKDAY` | `0` | The day of the week ahead (the weekly digest): 0 = Sunday … 6 = Saturday. |
| `DIGEST_HOUR` | `18` | From this hour (server time) on that day the week ahead is sent. |
| `DIGEST_GEOCODE` | on | `0` stops the worker from looking up event locations with Photon (photon.komoot.io). The week ahead's travel checks then only compare the locations' text. |

## Holidays

| Variable | Default | |
| --- | --- | --- |
| `HOLIDAYS_URL` | `https://openholidaysapi.org` | Where public and school holidays come from (OpenHolidays; only a country and a region code are sent). Empty turns the import off. The region is detected from the family's home coordinates with a reverse look-up at Photon (photon.komoot.io). See [Holidays](/self-hosting#holidays). |

## Assistant

| Variable | Default | |
| --- | --- | --- |
| `AI_ALLOW_PRIVATE_ENDPOINT` | off | `1` lets the families' AI endpoint be on a private network (Ollama, LM Studio). Web pages the assistant reads stay limited to public addresses. |
| `ASSISTANT_TICK_MS` | `1000` | How often the worker looks for chats waiting for an answer (and for recipe imports and bank syncs). |
| `ASSISTANT_MAX_CONCURRENT` | `4` | Answers written at once. |
| `ASSISTANT_NOTIFY_AFTER_SECONDS` | `30` | The "assistant finished" notification is only sent for answers that took longer. |
| `IMPORT_MAX_CONCURRENT` | `2` | Recipe imports shared from Safari run in the worker; this many at once. |

## Finance

| Variable | Default | |
| --- | --- | --- |
| `BANK_SYNC_MAX_CONCURRENT` | `4` | Bank syncs (comdirect) the worker runs at once; it looks for new ones every `ASSISTANT_TICK_MS`. |

## Knowledge base

| Variable | Default | |
| --- | --- | --- |
| `KNOWLEDGE_MAX_CONCURRENT` | `2` | Documents whose text the worker chunks for the search at once. |
| `KNOWLEDGE_CARD_CONCURRENT` | `1` | Document cards (summary, facts) the worker has the family's AI write at once. Only for families that set up the assistant. |
| `KNOWLEDGE_SCAN_CONCURRENT` | `1` | Scanned pages the worker has the family's AI write out at once (*Read with the assistant*, *Read Again with the Assistant*). Only for families that set up the assistant. |

## Appointment searches

| Variable | Default | |
| --- | --- | --- |
| `APPT_TICK_SECONDS` | `15` | How often due searches (and "Run now") are picked up. |
| `APPT_MAX_CONCURRENT` | `2` | Searches running at once. |
| `APPT_REQUEST_TIMEOUT_SECONDS` | `30` | Timeout per request to Doctolib, jameda and notification services. |
| `APPT_RUN_LEASE_MINUTES` | `30` | A dead worker's search is free again after this. |
| `APPT_RUN_RETENTION_DAYS` | `30` | How long the run history is kept. |
| `SCHEDULE_JITTER_PERCENT` | `15` | ± jitter on interval schedules. |
| `DOCTOLIB_CONCURRENCY` | `5` | Practices checked in parallel within one search. |
| `PROFILE_CACHE_TTL_DAYS` | `7` | How long Doctolib profiles (visit motives, agendas) are cached. |

## Docker Compose

These are read by `docker-compose.yml` itself, not by Ohana:

| Variable | Default | |
| --- | --- | --- |
| `OHANA_VERSION` | `latest` | The image tag to run; `sha-<commit>` pins one version. See [Updating](/self-hosting#updating). |
| `OHANA_PORT` | `8000` | The host port the `ohana` container is published on. |

## Per family, in the app

Some things aren't server settings but are set by each family's editors in the app: the AI
endpoint, model and keys (*Settings → Assistant*), notification channels and which events they
get (*Settings → Household → Notifications*), the home address (distances to practices), the
currency and the CSV formats of the finances, and the bank connections of finance accounts
(comdirect's API credentials, login and PIN). Keys, tokens and bank logins are stored encrypted
and never sent back to the app.
