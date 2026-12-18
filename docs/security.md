# Security

Ohana holds a family's calendar, finances, health appointments, documents and AI keys, so security
reports are very welcome.

## Reporting a vulnerability

Please report it privately, not in a public issue: through GitHub's
[private vulnerability reporting](https://github.com/fa-krug/ohana/security/advisories/new)
([what to write](../SECURITY.md#reporting-a-vulnerability)). A fix is published as a new image as
soon as it lands on `main`.

Only the newest image (`ghcr.io/fa-krug/ohana:latest`) gets security fixes: keep your server
[updated](/self-hosting#updating).

## How Ohana protects your data

- **Sign-in** with passkeys (WebAuthn) or passwords hashed with argon2id; failed password
  attempts are rate limited.
- **Tokens** (sessions, API tokens, setup links) are stored only as SHA-256 hashes. The tokens
  the app hands to an outside AI agent work for one hour and only for one family's API, never
  for the account (new tokens, password, email) or the administration; inside the family they
  can't change members, invites, notification channels, the assistant's settings or the family's
  files (they can read those), or delete the family.
- **Secrets at rest** (AI and search keys, notification tokens, SMTP passwords, the bank logins
  of synced finance accounts) are encrypted with AES-256-GCM and never sent back to the app.
  The backups hold them encrypted too: keep `AUTH_SECRET` / `ENCRYPTION_KEY` apart from them.
- **Documents and photos** are ordinary files in the data volume, not encrypted by Ohana: whoever can
  read the server's disk can read them. Use disk encryption if the machine could be stolen. Only
  members of the family get them from the server, documents always as a download a browser won't run,
  and what an editor left out of the knowledge base isn't there for viewers.
- **Families are separate:** every request is checked against the family's membership, and a
  family you're not in answers `404`. Server administrators manage accounts, not families' data.
- **Outbound requests** from the assistant refuse private network addresses (unless you allow
  your own AI endpoint), and requests to outside services time out.

## Running a server safely

- Serve Ohana over **HTTPS** only and keep `AUTH_SECRET` (and `ENCRYPTION_KEY`) secret.
- Leave private AI endpoints off (*Settings → Administration → Services*) unless your AI model runs
  on your own network.
- **Copy the backups off the machine**: they contain everything, and the documents may exist nowhere
  else. The
  [backup to S3-compatible storage](/self-hosting#backup-to-s3-compatible-storage) does it, encrypted
  with a key only you have (*Settings → Administration → Backup*).
- Update regularly: `docker compose pull && docker compose up -d`.
