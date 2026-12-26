# Self-hosting Ohana

Ohana runs as two containers from one image, sharing one volume:

- **`ohana`** serves the API and the sign-in pages on port 8000. At every start it applies
  the database migrations and loads the shared units and ingredients.
- **`ohana-worker`** runs the background jobs: assistant answers, appointment searches,
  the daily notifications, cleanup and the backups. It waits until `ohana` has migrated.
- **`/app/data`** (the volume) holds the SQLite database `ohana.db`, `media/` (the families'
  documents and photos) and `backups/`.

A Raspberry Pi 4 or any small VPS is enough. Images are published for `linux/amd64` and
`linux/arm64` at `ghcr.io/fa-krug/ohana`.

## Requirements

- Docker with Compose.
- A **domain name with HTTPS**. Passkeys only work over HTTPS on the domain in `APP_URL`, and
  the app talks to the server over the internet or your network. A reverse proxy (Caddy,
  Traefik, nginx) terminates TLS and forwards to port 8000. On a home network without a
  domain, password sign-in over plain HTTP works, but passkeys don't.
- **Disk space** for the families' documents: the files themselves are on the server, each content
  once, plus what is in the trash and the earlier versions of changed files (30 days each). The
  nightly database copies hold the documents' text, so they grow too. When the disk is full, an
  upload is refused and the original stays on the device. Put the volume on an SSD rather than an SD
  card, and [back it up](#backups): for many families this is the only copy.

## Install

```bash
mkdir ohana && cd ohana
curl -O https://raw.githubusercontent.com/fa-krug/ohana/main/docker-compose.yml
curl -o .env https://raw.githubusercontent.com/fa-krug/ohana/main/.env.example
```

Edit `.env`:

| Setting | |
| ------- | - |
| `APP_URL` | **Required.** The public address, e.g. `https://ohana.example.com`. Links in invites and notifications use it, passkeys are bound to its host, cookies are `Secure` when it starts with `https://`. |
| `AUTH_SECRET` | **Required.** A long random secret: `openssl rand -hex 32`. Keep it safe and don't change it (see *Secrets*). |
| `ENCRYPTION_KEY` | Optional key for stored secrets (`openssl rand -base64 32`); else derived from `AUTH_SECRET`. |
| `TZ` | The container's time zone (in `docker-compose.yml`, default `Europe/Berlin`): the server's time zone until an administrator picks another in the app. |
| `OHANA_VERSION` | Image tag to run (in `docker-compose.yml`, default `latest`; `sha-<commit>` pins one version). |

That's all the environment holds: the secrets and what the server needs before it can open its
database. **Everything else is set in the app** by an administrator, *Settings → Administration*
(*Verwaltung*): the modules, the time zone, the backup (also to S3-compatible storage), the
notification hours, the push relay, holidays, private AI endpoints, the passkeys' name and the
worker's tuning. A change applies within seconds, without a restart. The list with the defaults:
[Configuration](/configuration).

Start it:

```bash
docker compose up -d
docker compose logs -f ohana
```

## Reverse proxy

Forward your domain to the `ohana` container's port 8000. Long-lived responses (the assistant's
answers are streamed) must not be buffered.

**Large uploads must get through:** the app sends the family's documents, up to 100 MB each, in one
request. A proxy with a smaller limit refuses them (the app then shows the file as not imported), and
one with a short timeout cuts them off on a slow line. Ohana itself gives an upload 30 minutes. A
service in front of your server (Cloudflare, say) may have a limit of its own.

**Caddy** (gets certificates itself; no limits to raise):

```
ohana.example.com {
    reverse_proxy localhost:8000 {
        flush_interval -1
    }
}
```

**nginx:**

```nginx
server {
    listen 443 ssl;
    server_name ohana.example.com;
    # ssl_certificate …; ssl_certificate_key …;
    client_max_body_size 110m;       # the family's documents: up to 100 MB each
    location / {
        proxy_pass http://127.0.0.1:8000;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_buffering off;
        proxy_request_buffering off;  # pass uploads on as they come
        client_body_timeout 5m;
        proxy_send_timeout 5m;
        proxy_read_timeout 1h;
    }
}
```

**Traefik:** drop the `ports:` of the `ohana` service, put it on Traefik's network and add
labels like `traefik.http.routers.ohana.rule=Host(\`ohana.example.com\`)` and
`traefik.http.services.ohana.loadbalancer.server.port=8000`
([docker-compose.production.yml](../docker-compose.production.yml) is a working example). Traefik has
no size limit, but current versions end a request that takes longer than 60 seconds to arrive: raise
it for the entry point, e.g. `--entryPoints.websecure.transport.respondingTimeouts.readTimeout=30m`.

Proxies usually write the addresses of requests into their access log. An upload's address holds the
file's name, folder and tags: keep those logs short, or off.

## First run

1. Open `https://ohana.example.com/setup` and create the first account (a passkey or a
   password). It is the **administrator**. Or enter the server's address in the app: on a fresh
   server it opens the same setup and connects right after.
2. In the app, create your family. Invite the others from *Settings → Household* (an invite
   link creates their account), or, as administrator, create accounts under *Administration*:
   each gets a one-time **setup link**.
3. Locked out (forgotten password, lost passkey)? Print a new setup link:

   ```bash
   docker compose exec ohana ./docker-entrypoint.sh setup-link you@example.com
   ```

## The app

The family uses the app for iPhone, iPad and Mac. Enter the server's address, sign in in the
sheet that opens (passkeys work there), confirm *Connect*, and the app gets its own API token
(it shows under *Settings → Account → Signed-in devices*, where it can be signed out). Building and distributing the
app yourself: [apple/README.md](../apple/README.md).

Links in notifications (`https://ohana.example.com/f/…`) open a page with an *Open the app*
button, which opens the same place in the app.

## Modules

Every module is on by default. Turn off what your family doesn't use in *Settings → Administration
→ Modules*, e.g. the appointment searches (Doctolib and jameda, Germany only) elsewhere.

The health module's schedule (check-ups U1–J2, the STIKO vaccination calendar) is Germany's
too; outside Germany turn it off, or keep it for the adults' tetanus reminder.

A turned-off module disappears from the app, its API answers 404, the worker skips its jobs and
the assistant loses its tools. Its data stays in the database; turning it on again brings it
back. The calendar is always on.

## The assistant and AI

AI is set up per family in the app (*Settings → Assistant*): any **OpenAI-compatible** endpoint with
its key and model (OpenAI, Anthropic's or Google's OpenAI-compatible endpoints, OpenRouter, …),
optionally a model that creates images, e.g. recipe photos (from the same provider or another one
with its own key), and a web search key (Tavily or Brave). Keys are stored encrypted.

*Model* lists what the provider offers; search it by name, or type a model's ID if it isn't listed.
With **OpenRouter** one key reaches the models of many makers, for the assistant and for images:
the list has only those that can use the assistant's tools, or that create images.

To keep everything at home, run a local model with **Ollama** or LM Studio and allow private AI
endpoints (*Settings → Administration → Services*), then use e.g. `http://192.168.1.10:11434/v1` as
the endpoint. Without that setting Ohana refuses endpoints on private addresses. Pages the assistant reads
on the web are always limited to public addresses.

## Notifications

Channels are set per family in the app (*Settings → Household → Notifications*): Pushover,
Pushbullet, Telegram, email over SMTP, or **ntfy**. For ntfy, enter the topic URL (on
`ntfy.sh` or your own ntfy server, e.g. `https://ntfy.example.com/family`) and, for a
protected topic, an access token; subscribe to the topic in the ntfy app. *Settings → Household
→ What Ohana tells you* chooses which events go where.

### Notifications in the app

The app can get notifications itself, without a second app. Apple delivers them only when
they're signed with the app developer's key, which can't be part of an open-source server. So
every server sends them through a small **push relay** run by the project
(`https://ohana-push.fa-krug.de`, the code is [relay/](../relay/README.md)) that holds the key:

- Each person turns them on per device in the app (*Settings → Notifications on this device*),
  and can leave out families there. *Settings → Household → Notifications* chooses which
  events also go to the app (all of them by default); each appointment search has its own
  *Ohana app* switch. "Assistant finished" goes only to the person whose chat it was. Chores
  that are due (by their time, or 07:00 / 12:00 / 18:00 for the morning, day and evening, in the
  server's time zone) go to the app only, to those who chose the chore, and so does "your recipe is
  imported" for a recipe shared from Safari.
- What a notification says is **encrypted end to end**: the app makes a key and gives it only to
  your server, the server encrypts every notification with it, and only the device can read it.
  The relay and Apple see that a notification goes to a device, from which server and when,
  never its text or its link.
- Your server needs outbound HTTPS to the relay.

**Changed files** go through the relay too, without anyone turning notifications on: when a family's
documents change, your server has the relay wake Ohana's place in Finder and the Files app on the
members' devices. Nothing is shown, and the push holds only a random id per device and family, never a
name or contents. Without the relay the app looks for changes when it is opened and every 15 minutes
while it runs.

To turn notifications to the app off on your server, empty the push relay's address (*Settings →
Administration → Services*); the app then hides the switch and the channels work as before. Someone
who builds the app under their own Apple developer account runs their own relay and enters its
address there. Update that
relay before the app: one from before the pushes for changed files takes the app's token for them as
an ordinary one.

### The week ahead

Every Sunday from 18:00 (server time; the day and hour are in *Settings → Administration →
Notifications*) each family gets a look at
the next two weeks and what doesn't work out (overlaps, too little time between places, packed
days, long drives, events while the family is away, children needing more drivers than there
are adults free). The family's channels get every conflict and warning, each member's app what
concerns them; *Settings → Household → What Ohana tells you* turns it off.

For the travel checks the worker looks up where events are once a day: the locations of the
next two weeks' events go to **Photon** (`photon.komoot.io`, at most 25 new ones per family and
day; the results are kept in the database). Turn off looking up event locations in *Settings →
Administration → Notifications* to keep them at home; the checks then only compare the locations' text.

## Holidays

A family can import the **public holidays** and **school holidays** of its region (*Settings →
Calendar*): the worker adds them as day entries ("Holiday", "School holidays") from the start of
this year to the end of the next, and keeps them up to date once a day. Days someone deletes stay
deleted. The region follows the family's home address unless a family picks one.

- The holidays come from **OpenHolidays** (`openholidaysapi.org`, free, no key). Only a
  country and a region code go there (`DE`, `DE-BY`); what comes back is kept in the database
  for a week and shared by all families.
- To find the region, the home address's **coordinates** go to **Photon**
  (`photon.komoot.io`, a reverse look-up) when the address changes; a family that picks its
  region by hand sends nothing.

Empty the holidays' address in *Settings → Administration → Services* to turn the import off (the
app then hides the setting), or point it at your own OpenHolidays instance.

## Bank sync

A finance account can sync with **comdirect** (*Settings → Finance*, see
[the app](/app#syncing-an-account-with-its-bank)). The worker then talks to `api.comdirect.de`
over HTTPS, only when someone starts a sync, with the family's bank login (stored encrypted, see
[Security](/security)); turning finance off (*Settings → Administration → Modules*) turns it off too.

## Backups

The worker writes a consistent copy of the database every night (from 03:00, server time) to
`backups/ohana-YYYY-MM-DD.db` in the volume and keeps the newest 14 (both in *Settings →
Administration → Backup*; keeping none turns the copies off).
That protects against mistakes, not against losing the machine. The volume also holds the families'
documents and photos (`media/`), so keep a copy of both elsewhere: with the backup to S3-compatible
storage below, or by copying the volume's `backups/` **and `media/`** with a tool of your own, e.g.
restic on the host (`docker volume inspect ohana_ohana-data` shows its path).

To go back to one of these copies: `docker compose stop`, replace `ohana.db` in the volume with a backup (and delete
`ohana.db-wal` / `ohana.db-shm` next to it), `docker compose start`. A restored database needs
the same `AUTH_SECRET` / `ENCRYPTION_KEY` it was made with, or the stored AI keys and channel
tokens have to be entered again.

The server notices at its start that the database is an older one (it keeps a small
`files-state.json` beside it, leave that where it is): the apps then read the family's files anew.
Files added after the copy was made are still in `media/`, but the old database doesn't know their
names; they turn up among the family's files tagged **Recovered**, marked *New* and named by the
beginning of their SHA-256. Rename and tag them, or put them in the trash. (A database from before
files had no folders gets its folders made tags at the start, as any older one does.)

### Backup to S3-compatible storage

The worker can send everything worth keeping to a bucket at AWS, Cloudflare R2, Backblaze B2,
Hetzner, your own MinIO or any other service that speaks S3: each document and photo within
about a minute after it was added, every night's database copy, and one in between within about an
hour after documents changed (at most one an hour), so that a lost server doesn't take the names
and folders of the day's documents with it. Make a **private** bucket and a
key that may list, read, write and delete in it, then enter them in *Settings → Administration →
Backup*: the endpoint, the region, the bucket, a prefix (a folder in the bucket, e.g. `ohana`), the
access key ID and its secret, and an encryption key (`openssl rand -base64 32`). *Test Connection*
writes, reads, lists and deletes a small object there with what you entered, before you save it, and
says what is wrong: the key refused, no such bucket, another region, no answer. The secret and the
encryption key are stored encrypted and never shown again (a blank field keeps them).

For Cloudflare R2, for example: endpoint `https://<account id>.r2.cloudflarestorage.com`, region
`auto`, an R2 API token with *Object Read & Write* on the bucket (its access key ID and secret).

| Service | Endpoint | Region |
| --- | --- | --- |
| AWS | `https://s3.<region>.amazonaws.com` | e.g. `eu-central-1` |
| Cloudflare R2 | `https://<account id>.r2.cloudflarestorage.com` | `auto` |
| Backblaze B2 | `https://s3.<region>.backblazeb2.com` | e.g. `eu-central-003` |
| Hetzner | `https://<location>.your-objectstorage.com` | e.g. `fsn1` |
| MinIO | e.g. `http://192.168.1.10:9000` | `us-east-1` |

Saving applies it within a minute; `docker compose logs ohana-worker` shows lines beginning with
`[backup]`, and *Settings → Administration → Backup* (and, for every family, *Settings → Knowledge*)
when the last backup went through or that it didn't.
The app shows that to the editors of every family on the server, so it names no file and no address:
the log does.

**When a document or photo is missing on the server** although the database has it (a damaged disk, a folder
deleted by hand), the worker fetches it back from the bucket (a document is checked against its SHA-256). While it can't,
the app says "1 document is missing on the server" and the copy in the bucket stays, however long.
Importing the same document again puts it back too. If *all* documents are gone and only an empty folder
`media/files` is left, that looks like a disk that isn't mounted and nothing is fetched: mount it, or
delete the empty folder to have the documents fetched.

**If the whole `media/` folder was lost** while the database is fine, restore the backup and then put
your own database back in place of the restored one:

```bash
docker compose down
docker compose run --rm ohana sh -c 'mkdir data/aside && mv data/ohana.db* data/aside/'
docker compose run --rm ohana restore-s3
docker compose run --rm ohana sh -c 'rm data/ohana.db* && mv data/aside/ohana.db* data/ && rmdir data/aside'
docker compose up -d
```

What `restore-s3` says about names that are lost and the tag *Recovered* is about the restored
database; yours knows them.

- **The encryption key** is optional but recommended: with it, the storage only holds encrypted
  objects with meaningless names. It sees how many there are, how large, and the days (and times)
  of the database copies. **Write the key down somewhere that isn't this server** (a password manager),
  together with `AUTH_SECRET` / `ENCRYPTION_KEY` and the bucket's settings. If it is lost, the backup
  is worthless; nobody can recover it. Without encryption, whoever can read the bucket can read every document.
- **Setting or changing the key later** starts a new backup beside the old one, in a folder of its
  own (the app asks first, and shows the key's id, which names that folder: `encrypted-<id>`). Delete the old one (`media/` and `db/`, or the other `encrypted-…` folder) in the storage once
  the app says the backup is complete.
- **How long things stay:** the newest nightly database copies (as many as are kept) and the newest five of
  those in between. A document or photo deleted in
  Ohana stays in the bucket for 30 more days, longer only while one of these copies still needs it.
- **One bucket folder per server:** two servers with the same bucket and prefix would mix up and
  delete each other's copies.
- An upload cut off by a crash can leave invisible parts behind that cost storage: give the bucket a
  lifecycle rule that removes incomplete multipart uploads after a few days, where the service offers it.

**To restore** onto a new machine, set up `.env` as it was (the same `AUTH_SECRET` /
`ENCRYPTION_KEY`) and, before the first start, run `restore-s3`. The backup's settings are in the
database it restores, so the command asks for the storage (secret and encryption key without echo),
or takes flags:

```bash
docker compose run --rm ohana restore-s3        # asks for endpoint, bucket, region, prefix, keys
docker compose run --rm ohana restore-s3 \
  --endpoint https://<account id>.r2.cloudflarestorage.com --region auto \
  --bucket my-family-backup --prefix ohana --access-key-id … \
  --date 2026-11-01                             # the copy of a night instead of the newest
docker compose up -d
```

The secret access key and the encryption key are never flags: they are asked for, or read from
`BACKUP_S3_SECRET_ACCESS_KEY` / `BACKUP_S3_ENCRYPTION_KEY` (and the other settings from `BACKUP_S3_*`,
which only this command reads), e.g. `docker compose run --rm -e BACKUP_S3_SECRET_ACCESS_KEY=… ohana
restore-s3 …`. The restored database brings the backup's settings back with it; with a different
`AUTH_SECRET` / `ENCRYPTION_KEY` the secret and the encryption key have to be entered again in the app.

It only writes into a volume without a database. On a server that still has one, run `docker compose
down` and move `ohana.db` (with `ohana.db-wal` and `ohana.db-shm`) out of the volume first. The
documents and photos come back too, each document checked against its SHA-256, and the command says
what is missing or damaged and then ends with an error. Documents added after the copy was made are
tagged **Recovered**, as described above; the command says how many. (`--date
2026-11-01T1430` takes a copy from between the nights; a date that doesn't exist lists them all.) If the connection breaks off, run it again: it goes
on where it was. What else was entered after the database copy was made is lost. The apps stay signed in if
they were when the copy was made.

**Try it once**, before you need it: on another machine (or with another volume), run `restore-s3`
there, start it, and **turn its backup off in *Settings → Administration → Backup*** (or give it
another prefix) right away: the restored settings back up into the same place otherwise. Better
still, start the test server's worker only after that (`docker compose up -d ohana`).

## Updating

```bash
docker compose pull && docker compose up -d
```

Migrations run when `ohana` starts. Every change that lands on `main` and passes the tests is
published right away, there are no separate releases. Image tags:

- `latest` (and `main`, the same): the newest version.
- `sha-<commit>` (e.g. `sha-56275e0`): one exact version, to pin it or go back (set
  `OHANA_VERSION=sha-56275e0` in `.env`). `/api/v1/server` shows the running version as
  `<version>+<commit>`.

Before updating, glance at the commits since your version on GitHub. Going back to an older
image after a database migration isn't supported: restore a backup instead. The app checks the server's API version and asks
you to update the server when it's too old; the server's API only grows, so older apps keep
working with newer servers.

## Secrets

Notification tokens, SMTP passwords, AI / search keys and the backup's secret and encryption key are encrypted (AES-256-GCM) with
`ENCRYPTION_KEY`, or a key derived from `AUTH_SECRET`. Changing that key makes them
unreadable: they have to be entered again. Sessions, API tokens and setup links are stored only
as SHA-256 hashes; passwords as argon2id.

## Troubleshooting

- **Settings from the environment of before:** variables such as `DISABLED_MODULES`,
  `BACKUP_S3_*` or `PUSH_RELAY_URL` were taken over into the app's settings at the first start of a
  server with them (the log says so) and are no longer read; the log warns while they are still set.
  Take them out of `.env`.
- **Passkeys fail:** `APP_URL` must be exactly the address in the browser (scheme and host),
  over HTTPS. To allow a second domain, set `WEBAUTHN_RP_ID` and `WEBAUTHN_ORIGIN` (comma
  lists).
- **The app says the server is too old:** pull the newest image.
- **Health:** `curl https://ohana.example.com/api/health` → `{"status":"ok"}`;
  `/api/v1/server` shows the version and the modules that are on.
