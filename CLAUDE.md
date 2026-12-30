# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

**Ohana** is one app for a family: calendar, finance, meals, chores, doctor appointments,
check-ups and vaccinations, the family's documents and an AI assistant. It is **open source and self-hosted** (server AGPL-3.0, app MPL-2.0). The
repository holds **`server/`**, the server (JSON API, the few sign-in pages, worker; Hono +
SQLite, one Docker image on GHCR), **`apple/`**, the native SwiftUI app for iOS/iPadOS and
macOS, the **only client**: there is no web UI (see *Native app* below), and **`relay/`**, the
push relay fa-krug runs for every server's notifications to the app (see *Push to the app*). Paths in this file are
relative to `server/` unless they start with `apple/`. It replaced `fa-krug/family-planner`,
`fa-krug/cookless` and `fa-krug/findmyappointment`; [docs/plan.md](docs/plan.md) has the
decisions and the phases (all done, phase 8: headless, open source, self-hosted).
Self-hosting: [docs/self-hosting.md](docs/self-hosting.md); the API:
[docs/openapi.yaml](docs/openapi.yaml) (keep it in step with route changes).
**`docs/` is also the website** https://ohana.fa-krug.de (VitePress: `docs/.vitepress/config.mts`,
`cd docs && npm run dev` / `npm run build`; GitHub Pages via `.github/workflows/pages.yml` on pushes
to `main` touching `docs/`): the quick start, guides, API reference (`/api-reference.html`, Redoc
over `openapi.yaml`, served locally), Imprint and privacy policy (`docs/legal/`, contact details in
`docs/.vitepress/operator.ts`; the privacy policy covers the app too: update it when the app starts
using a new permission or service). Links from `docs/` to files outside it stay relative (they
work on GitHub) and become repository links on the site. Keep new pages in the sidebar.
fa-krug's own server runs at https://ohana-app.fa-krug.de.

## Commands

Run in `server/`:

```bash
npm run dev           # server on http://localhost:3000 (tsx watch) + the pages' script (esbuild --watch)
npm run worker        # background worker (tsx worker/index.ts)
npm test              # Vitest (tests/*.test.ts)
npm run typecheck     # tsc --noEmit
npm run build         # bundles client/auth.ts → public/assets/auth.js (the only build step)
npm start             # the server without watching (tsx http/index.ts)
npm run db:generate   # Drizzle migration from lib/db/schema.ts changes
npm run db:migrate    # apply migrations to DATABASE_FILE (default ./data/ohana.db), then db:seed
npm run db:seed       # load the shared units + ingredients (idempotent; also run at server boot)
npm run setup-link -- <email>   # print a new setup link for an account
npm run restore-s3 -- [--date YYYY-MM-DD] [--endpoint … --bucket … --region … --prefix … --access-key-id …]   # the S3 backup back into an empty data folder (flags, BACKUP_S3_* or questions)
npm run mock-ai       # scripted OpenAI-compatible stand-in on :4011 (needs the setting services.aiAllowPrivateEndpoint)
```

## Architecture

- **Stack:** Node.js 22, TypeScript run by `tsx` (no compile step; also in the image),
  [Hono](https://hono.dev) on `@hono/node-server`, Drizzle ORM over SQLite (`better-sqlite3`,
  WAL). Schema in `lib/db/schema.ts`, migrations in `drizzle/`. No React, no Tailwind.
- **Two processes, one image:** `docker-entrypoint.sh server` (alias `web`) migrates then serves
  `http/index.ts`; `docker-entrypoint.sh worker` runs `worker/index.ts` (waits for the
  migrations, takes over the environment and re-reads the settings with every turn of its loop; every
  `advanced.apptTickSeconds` (15): the appointment `SearchRunner`, and every `advanced.workerTickSeconds` (60) `lib/maintenance/cleanup.ts`, the nightly
  `lib/maintenance/backup.ts`, `lib/notifications/daily.ts`, `lib/health/notify.ts` and the `S3BackupRunner`; the loop itself ticks every
  `advanced.assistantTickMs` (1000) for the assistant's `ChatRunner`, the meals' `ImportRunner` and the
  calendar's `HolidayRunner`, the knowledge base's `KnowledgeRunner`, `KnowledgeCardRunner` and `KnowledgeScanRunner` and the changed files' `FilesPushRunner`;
  turned-off modules' runners don't run; the same tick runs finance's `BankSyncRunner`). `docker-entrypoint.sh setup-link <email>` prints a setup link, `restore-s3` restores the S3 backup. Long-running jobs
  (appointment searches, assistant turns, notifications) belong in the worker, never in a
  request.
- **HTTP (`http/`):** `app.ts` `createApp({ db })` (tests: `app.request(…)`, see
  `tests/http-app.test.ts`) runs every request in a request context
  (`lib/http/request-context.ts`: `AsyncLocalStorage`; `cookies()` / `headers()` /
  `perRequest()` replace `next/headers` and React's `cache`; cookies set there become
  `Set-Cookie`), adds a strict CSP to HTML, gzips JSON answers of 1.4 kB and more
  (`compress.ts`; never streams, photos or files), mounts `auth-api.ts` (`/api/auth/*`: the sign-in
  pages' JSON routes, all `assertSameOrigin`: login, register, setup, setup-link, logout,
  password, skip-passkey, email, language, pair, invites/accept, and the WebAuthn ceremonies
  `webauthn/{login,register,add,reauth}/{begin,complete}`), `api.ts` (`/api`: health,
  `/v1/server`, `/v1/me[/…]`, `/v1/admin/…`, `/v1/invites/…`, `POST /v1/families`, the
  separate family routes, the family API, `/images/…`), `pages/routes.tsx` and the static
  files of `public/` (`assets/auth.css`, the built `assets/auth.js`, icons, a `sw.js` that
  unregisters the old web app's service worker).
- **Pages (`http/pages/`):** server-rendered with `hono/jsx` (`jsxImportSource` in tsconfig),
  `layout.tsx` (`Layout`, `Card`, `Field`, language switch), `auth.tsx` (`/login`, `/setup`,
  `/setup-link/:token`, `/invite/:code`, `/onboarding`, `/device/pair`), `account.tsx` (`/`:
  signed in, open the app; `/account[?state=]`: passkeys, email (password or passkey reauth),
  password, deleting the account (password or passkey reauth), sign out; with `state` (the app's, `validPairState`) changes end at
  `ohana://account-callback?state=…&changed=passkey|email|password|deleted`; `/f/*`: an *Open the
  app* button for `ohana://f/*`, the target of notification links). Forms are
  `data-form="…"`, handled by `client/auth.ts` (`@simplewebauthn/browser`, `homeFor`),
  bundled by `scripts/build-client.ts`. Texts are rendered by the server (`getI18n()`).
- **Auth (`lib/auth/`):** passkeys (`@simplewebauthn`, ceremony state in a signed cookie) and
  argon2id passwords; family-planner's `pbkdf2-sha256$…` hashes are still verified and replaced
  at the next sign-in. Sessions (the sign-in pages' browser), API tokens (the app, scripts) and
  setup links are rows of `auth_tokens` (`kind` session | api | setup) holding only the SHA-256
  of the token (`tokens.ts`). A session opened with a setup link has `canReset` (may set a
  password without the old one). `session.ts`: `getAuth()` (session cookie of the current
  request, memoized per request and cookie value), `getApiUser(req, familyId?)` (Bearer API
  token). **Agent tokens** (`token-scope.ts`): API tokens with `family_id` set (name "AI agent",
  1 hour, minted by `POST /families/{id}/agent/token`) work only for `/api/health`,
  `/api/v1/server` and `/api/v1/families/{that id}[/…]`, else 403 (`OUT_OF_SCOPE`); inside it
  `agentMayChange` (checked by `createFamilyApi`) holds back writes to members, people, invites,
  notification channels / events, `/ai/settings|models|test`, `/ai/memories`, the knowledge base's
  page scans and `POST /knowledge/cards`, a document's people (`PATCH /knowledge/documents/{id}`), the family's tags (`POST /knowledge/tags[/rename|/remove]`), the family's files (`/knowledge/files`: GET only; a chat turn an
  agent token asked for has `ChatContext.agent`, so the tools marked `notForAgents` are off too) and deleting the family (`AGENT_HOLD`); checked by
  the `/api` middleware in `http/api.ts` (every Bearer request) and again where users are
  resolved: `apiAuth` (me / admin / invites: never), `getApiUser` / `requireFamilyApi` (the
  family asked for), the family API's `authenticate` (the path's; `Ctx.scopedTo`). A new route
  taking a Bearer token outside a family must go through one of them. `GET /me/tokens` lists them
  (`familyId`, `expiresAt`). `config.ts`: `WEBAUTHN_RP_ID` / `WEBAUTHN_ORIGIN` default to `APP_URL`'s host / origin,
  `cookieSecure()` when `APP_URL` is https. Password sign-in is rate limited
  (`rate-limit.ts`). Onboarding steps: SET_CREDENTIALS (admin-created account, via setup link)
  → ADD_PASSKEY (optional) → COMPLETED. The first account (`/setup`, only while there are no
  users) is an admin. **Deleting one's own account** (`account-deletion.ts`): `DELETE /me/account
  {currentPassword}` (without a password: a passkey on the server's `/account`), `GET /me/account`
  `deletion` {confirm, blocked, families}; a family they're the only member of goes with its data and
  files; 409 for the last administrator (one who never signed in doesn't count).
- **Families (`lib/families/`):** every piece of data belongs to a family; members are
  `editor` or `viewer` (`roles.ts`: `requireRole` gives 404 to non-members, 403 to viewers
  where an editor is needed; an `Actor` with `admin: true` is used only by the admin actions).
  A family always keeps an editor.
  Members without an account (children, grandparents) are rows of `family_people`
  (`people.ts`: names unique per family, editors add / edit / remove); adding one may create
  an invite for them (`invites.person_id`, `createInvite(..., personId)`): accepting it makes
  the account a member and deletes the person (the membership takes their birthday, a
  nameless account their name). Birthdays ("YYYY-MM-DD", optional, not in the future) are on
  `family_people` and per family on `family_members` (`setMemberBirthday`: members set their
  own, editors anyone's); `birthdays.ts` (browser-safe: `ageOn`, `birthdaysIn` a range, 29 Feb
  → 28 Feb in other years). `familyNames` (accounts + people, with ids and birthdays) are the
  "who is it for" chips when booking an appointment, the members the assistant's system
  prompt names with their ages, and the birthdays of the calendar (GET `/families/{id}`
  `birthdays` by day via `dayExtras`, shown by the app's calendar)
  and of the overview (next 30 days, `familyDashboard`). **Colors:** every account and person
  has one of a fixed palette (`colors.ts`, browser-safe: `MEMBER_COLORS` keys → hex,
  `pickMemberColor`: the first unused, else the least used; `member-colors.ts`
  `nextMemberColor`), `family_members.color` / `family_people.color`; new members get a free
  one, accepting a person's invite keeps theirs; members change their own, editors anyone's
  (`PATCH /household/members/{id}` / `people/{id}` `color`; duplicates allowed). **Photos**
  (`photos.ts`): `family_members.photo` / `family_people.photo` (path under `MEDIA_ROOT`,
  `members/<familyId>/<id>_<ms>.webp`, a 512² WebP; `photo` in every member DTO, the app loads
  `/api/images/<photo>`, `serveImage` gives it to the family's members only). The upload is kept
  too (`photo_original`, upright, ≤ 2048 px, `…_original.webp`) with the chosen crop
  (`photo_crop`, JSON `{x, y, w, h}` fractions of the original; household DTOs `photoOriginal`,
  `photoCrop`): `PUT /household/members/{id}/photo[?x=&y=&w=&h=]` (own, editors anyone's) and
  `…/people/{id}/photo` (editors), raw image or multipart `image` (`lib/api/upload.ts`, shared
  with recipe photos; no crop: sharp's attention), `PATCH …/photo {crop}` re-cuts the square from
  the original (409 without one), `DELETE`; replacing / removing a member, person or family deletes
  the files, accepting a person's invite keeps theirs. The family has one too (`families.photo` /
  `photo_original` / `photo_crop`, `members/<familyId>/family_<ms>[_original].webp`, `familySlot`): editors
  `PUT|PATCH|DELETE /household/photo` → `{photo, photoOriginal, photoCrop}`, also in `GET /household`, and
  `photo` in every `FamilyDto` (`GET /me` `families`). App: Settings → General's big `FamilyBadge`
  (it shows the photo over the initial) is the control; `Features/Settings/EditablePhoto.swift` is the
  one photo control (pick, crop, upload, remove) the member page and the family share.
- **Family REST API** (`lib/api/family-api.ts`, family-planner's `handler.ts`): `http/api.ts`
  runs `createFamilyApi([...routes])` for `/api/v1/families/{id}[/…]`; the first route is
  `handleDisabledModules` (`lib/api/disabled-modules.ts`).
  Each module adds a route function `(ctx: Ctx) => Promise<Response> | null` (null: not my
  path) to that list. `Ctx` has `db`, `store` (calendar part of family-planner's `Store`),
  `finance` (its finance part), `rest` (path after the id), `principal`,
  `requireUser()`, `load(need)` / `loadWith(need, query)` with `need` = `edit` | `view`
  (404 for non-members — admins too —, 403 "You can only view this family" for viewers).
  Signed in by an API token (Bearer; the session cookie is still accepted, writes with it need
  a same-origin request). The separate routes (`/recipes`, `/geocode`, the
  autocompletes, `/api/images`) take API tokens only (`lib/families/api.ts`
  `requireApiUser` / `requireFamilyApi`). `HttpError` / `AuthError` / `ZodError` become
  `{ "error": … }`. Input helpers in `lib/api/http.ts`. Paths and JSON shapes are
  family-planner's, so its scripts keep working.
- **Calendar (`lib/calendar/`):** family-planner's vacation module.
  `store.ts` is the calendar part of its `Store` interface over Drizzle (`DrizzleCalendarStore`,
  snake_case rows, promise API); `vacation.ts` (types per year, entries, notes),
  `family-routes.ts` (GET/PATCH family, `export`/`import`), `gaps.ts` (`gapDays`), `dates.ts` and
  `core.ts` (pure client logic) are ported with few changes; there is no calendar feed (the app
  syncs with Apple Calendar instead). Tables `cal_entry_types` (PK
  family+year+id), `cal_entries` (with the day's `year`, composite FK to its type: deleting a
  type cascades to its days; never `INSERT OR REPLACE` a type), `cal_notes`. A type belongs to
  a member (`member_user_id` / `member_person_id`, API `memberId`; POST without one: the
  caller; removing the member clears it) and takes the member's color: `listTypes` derives
  `color` from it (`typeShade`: their first type of the year by position the color itself, each
  further one another shade); a nobody's type (e.g. the holiday types) may have a palette color
  of its own (`color_key`, API `colorKey`, shaded per color the same way; none: gray; giving the
  type to a member clears it; the type editor shows the palette for "Nobody"); GET
  `/families/{id}` lists `members` with their colors. Export files name a type's member (matched
  by name on import) and keep `colorKey`. Order: `position`, `POST /types/order {ids}` (all of the
  year's, first to last; the assistant's `manage_entry_types` "order", undone the same way); the app
  drags rows (`onMove`; on the Mac, whose grouped Form ignores it, `CalendarTypeDragItem`).
  `apple_sync` (API `appleSync`, default true, family-wide; exported, copied with the year): whether
  the type's days go to Apple Calendar (`AppleSyncMapping.spans` leaves the others out, so turning
  it off removes their runs there); a switch on each row of Settings → Calendar's types.
  `cover_only` (API `coverOnly`, default false; exported, copied with the year; the type editor's
  *Only when covering*, for `covers` types): its days without a `needs_cover` entry aren't shown:
  the app's calendar cells and its Apple Calendar sync (`CalendarMath.isHidden`,
  `CalendarStore.cellTypes` / `AppleSyncMapping.spans`) and the overview's upcoming runs (`gaps.ts`
  `hiddenEntry` in `summary.ts`, so the widgets too) leave them out; a selected day's details and
  selection chips, stats, gaps and the API still have them.
  Icons are SF Symbol names the app draws (`icons.ts`): a type's `icon` (null: its role's,
  `ROLE_ICONS`; the API always answers one) and a note's `icon` ("" or a symbol; an import's
  emoji moves into the comment).
  `createFamily` adds the preset types (`presets.ts`, the creator's) in the creator's
  language. Export / import of the family file: `GET /export`, `POST /import` (checks in
  `lib/calendar/export-file.ts`; family-planner's Clone isn't ported); the overview shows
  `lib/calendar/summary.ts`.
- **Holidays (`lib/calendar/holidays/`):** public and / or school holidays of the family's region
  imported as day entries. `openholidays.ts` (OpenHolidays client, the setting `services.holidaysUrl`, default
  openholidaysapi.org, empty = off, `GET /api/v1/server` `holidays`; `parseHolidays` keeps only
  FullDay `Public` / `School` ones; `appliesTo`: nationwide, or a subdivision S with region
  `=== S` or starting with `S-`), `region.ts` (Photon reverse look-up of the home coordinates →
  country + state matched by folded name against the subdivisions, then city / county /
  district against their children, no match: the country, unknown country: unsupported;
  `regionNames`), `settings.ts` (`holiday_settings`: kinds, `region`, `region_auto` /
  `region_from`, `region_names`, `synced_region` / `import_from`, `requested_at`, `status`; the
  DTO; `holidaysByDay` for GET `/families/{id}` `holidays`, from `holiday_cache` only),
  `sync.ts` (worker: `HolidayRunner.tick` picks families with `requested_at` due in the fast
  loop, one round at a time; `requestDailyHolidaySyncs` in the 60 s tick; `syncFamily`: Jan 1
  this year – Dec 31 next, into the year's type `holiday` / `school-holidays` (made when missing:
  last year's copied, else the preset; never changed), `holiday_days` records what it wrote (a
  deleted day stays deleted, a day the source drops from today on goes; a day the user already
  had in the type isn't recorded, so it stays theirs); `pruneHolidays`: a kind
  off or another region removes recorded days from today on, a new region imports from today
  (`import_from`); failures: status `failed`, retried after `RETRY_MS`; `holiday_cache` per
  country / kind / year, refetched after 7 days, an old copy used when it fails), `routes.ts`
  (`GET/PUT /holidays`, `GET /holidays/regions[?country=]`; PUT detects the region inline with a
  5 s limit and prunes at once). The family file import clears `holiday_days` and asks for a
  sync (`entriesReplaced`); `setHomeAddress` asks for one (`homeChanged`). Tests inject
  `HolidaysEnv` (`source`, `reverse`); fixtures in `tests/fixtures/holidays/`. App:
  `Features/Calendar/CalendarHolidaysSection.swift` (Settings → Calendar → Holidays: the two
  toggles, the region picker sheet, reloads the calendar while `status` is `pending`; hidden in
  the demo and without the server's `holidays`); the names show on days wherever birthdays do
  (`CalendarStore.holidays`, `CalendarText.holiday`).
- **Finance (`lib/finance/`):** family-planner's finances. `store.ts`
  is the finance part of its `Store` over Drizzle (`DrizzleFinanceStore`, snake_case rows,
  promise API; `replaceFinance` runs inside the calendar store's `replaceContents`, so an
  export file's import is all or nothing), `finance.ts` (routes under
  `/api/v1/families/{id}/finance/...`, `applyTransactionOps` with `inverse` undo ops,
  `matchSplits` / `matchTransfers` / `autoCombine`, import hashes, `financeSummary`, `exportFinance` /
  `parseFinanceImport` / `copyFinance`), `net.ts` (net counting: transfer groups and split bookings,
  `loadLinks`, `netItems`, `netTotals`, `similarKey`), `benchmark.ts` (the statistic average: within a
  top-level category money in and out cancel out, the app's `benchmarkValues`; its old `net` option
  is ignored, always true), `amounts.ts` (`cleanAmount`), `category-tree.ts` (the tree, and
  `resolveCategory` / `findCategory`: by id, name or path). **No income or expense categories**
  (migration `0040`: `kind` is always "both", an older app's is ignored): any category takes money in
  and out, and within a category they cancel out in every total (`netTotals`: the summary over the
  range for totals and categories, within each month for the months, the list's totals, insights'
  *changes*; uncategorized money as it is), so a refund or a sale lowers what its category cost;
  GET /finance's categories carry `inCount` / `outCount` (`category-counts.ts`), which the app's pickers
  (`FinanceCategoryTree.roots(for:)`, the usual way first) and the comparison (`usuallyIncome`) read,
  and categorizing tells the model each category's usual way (`usualWay`) and prefers similar rows
  going the same way (`matchSimilar`). `summary.ts` is the overview card,
  `presets.ts` the default categories `createFamily` adds (creator's language). Tables
  `fin_settings` (currency, CSV mappings and benchmark as JSON text), `fin_categories` (tree
  via `parent_id`), `fin_accounts`, `fin_transactions` (`transfer_id`, `split_of`,
  `import_hash` unique per family, `source` manual | csv | bank: where it came from, in the DTO,
  the export file and the `source` filter of `findTransactions` (list route, the assistant's
  `list_transactions` / `analyze_transactions`); migration 0026 guessed it for older rows: hashed
  ones added to a linked account after linking bank, other hashed ones csv). References inside a family are composite FKs without an
  action (SQLite can't null one column of a composite key): the store moves or clears them
  before deleting (category → parent, parts of a deleted booking become normal). Within a
  day transactions list newest created first, then in insertion order (rowid); one request's
  ops share one `created_at`. CSV files are parsed by the app; the server stores the saved
  formats (`fin_settings.csv_mappings`). Auto-categorize calls the assistant's
  `POST …/ai/categorize` (so it's off with the assistant). Receipts are scanned and read in
  the app only (`apple/…/Finance/ReceiptScanner.swift`: VisionKit's document camera, Vision
  text recognition, `ReceiptParser`; optionally also a PDF, see Scanning); it saves a plain
  transaction, then sorts it with `…/ai/categorize` (`ids`).
  **Insights** (`lib/finance/insights.ts`, `GET /finance/insights?from&to&today`, members): counted
  like the summary (`netItems`), payees told apart by `similarKey` (also the list's `payee` filter
  and `GET /finance/payees?…the list's filters…&limit`, `payeeTotals`: a category's payees);
  `changes` (expenses per month by category against the up to 12 completed months before `from`,
  `baseline`, increases ≥ 20 €/month and ≥ 15 %, with the payees that grew), `recurring` (by payee,
  then amount series within ×1.4, gaps keeping to week | month | quarter | half | year, ≥ 75 %
  regular; up to `today` whatever the period; status active | new | stopped, `change` = price
  change within a year), `frequent` (≤ 30 € expenses, ≥ 2 a month, not regular ones), `issues` of
  the period's transactions that aren't transfer legs or in a split: duplicate (same amount, ≤ 2
  days, same payee folded; two of one account and origin only when typed for the same day),
  unpaired (transfer words or another account's name, not among the suggested pairs, ≥ 2
  accounts), amount (≥ 3× the payee's median of ≥ 5 earlier ones and ≥ 50 € above), category (not
  the payee's usual one: ≥ 4 categorized, ≥ 75 %, nor above / below it in the tree);
  `uncategorized`, `transferSuggestions`, `balanceDrift`. Thresholds are constants there.
  `buildInsights` reads the whole history, so its answers are kept in memory (per family, period and
  `today`; shared, never change one) until `fin_revisions.revision` moves: triggers (hand-written in
  `drizzle/0056_finance_revisions.sql`) raise it with every row of the tables the insights read,
  whichever process writes; a table they newly read needs its triggers too. "Looks
  fine": `fin_insight_dismissals` (family + `key` "<kind>:<ids>" / "recurring:<payee>:<interval>",
  migration `0036`; cleared with the finances, never exported), `POST /finance/insights/dismiss
  {key}`, `DELETE …/dismiss/{key}` (editors). Assistant: `finance_insights`, `dismiss_finance_insights`
  (undo: the DELETE / POST), `list_transactions` `payee`. App (`FinanceInsightsView.swift`): the
  overview's cards *Worth a look* (drift → the account's "Not from the bank" rows, transfers → the
  transfer sheet, issues → the editor or `FinanceDuplicateSheet`, uncategorized), *What changed*,
  *Regular payments* (a tap: the payee over all time), *Small amounts that add up*; every number
  opens what's behind it (`FinanceOverviewActions`, given by `FinanceScreen`, passed to each card):
  tiles and totals the period's transactions of their kind, a month row its month, a category
  (breakdown, comparison, statistic average, changes) `FinanceCategoryDetailSheet` with its payees
  (`FinanceStore.payees`) → `FinanceFilter.payee`; `FinanceActiveFilters` shows what the list is
  narrowed to; `FinanceStore.insights` loads with the summary (quietly, cached per period,
  prefetched), each request of the overview once (`loadSummary` joins a load of the same period and
  revision; a month's own summary is its comparison's, `FinancePeriod.covers`), the numbers before the
  comparisons, the month before the one shown loaded ahead (`loadAhead`, `Prefetch.finance`), *Show
  more* only the next page (`offset`, `FinanceTransactionList.appending`), `dismissInsight` with Undo in the toast (`restoreInsight`). A load goes on when its page goes away
  (`revisionChanged`, a task of its own: the launch goes through the tabs, and a cancelled load was never asked again). Keeping the page
  quiet: an answer equal to the one shown isn't assigned (`FinanceStore.show(_:_:)`), the copies' states aren't
  observed (`showsStaleCopy`, `couldNotUpdate` are), an `.animation(_:value:)` never wraps the list or the page (it
  animates every row that changes with it; the overview's cards are the exception: they move together, and the
  insights of the period before stay dimmed, `insightsOutdated`, until this one's are there), and the overview's cards are placed by `FinanceTwoColumns`, never by a
  `ViewThatFits` of two arrangements (it builds every chart twice). The category donut is a `Shape` of
  its own (`FinanceDonut`): Swift Charts' `SectorMark` trapped on a NaN while animating on iOS 27, so never use it. The demo answers
  `/finance/payees` and `?payee=`, not the insights.
  **Bank sync** (`lib/finance/bank/`): an account can be linked to a bank (`fin_bank_links`,
  PK family + account, composite FK to `fin_accounts` ON DELETE CASCADE: deleting / clearing /
  importing a family file drops it; never exported): `provider`, `credentials` (sealed JSON, never
  in a DTO or log), `iban` or `card` (a credit card's last 4 digits), `session` (sealed refresh
  token, ~20 min: no new TAN), `synced_through`, `last_sync_at`, `synced_from` (the first sync's
  first day: a floor), `bank_balance_cents` / `bank_balance_at` (the booked balance the last sync
  that brought one told; cleared with the history), the lockout guards `unconfirmed_tans` /
  `login_refused`. Providers implement
  `types.ts` `BankProvider` (`fetchStatement` with `SyncHooks`), registry `providers.ts`; the only
  one is `comdirect.ts` (its REST API: password grant → session → validate asking for
  P_TAN_PUSH → push polled / photoTAN or SMS TAN typed → PATCH → `cd_secondary` → v2 balances
  (by IBAN, else the only Girokonto; its `balance`, the booked Kontostand, is
  `BankStatement.balanceCents`, never `availableCashAmount`, which takes pending bookings off) →
  BOOKED transactions, 500 per page, `min-bookingDate`;
  `mapTransaction` / `remittanceLines`: exact cents, payee by direction, 37-char remittance
  windows, SEPA reference lines dropped; a card: `allbalances?productType=CARD` (with each card's booked
  `balance.balance`, the statement's `balanceCents`, negative what's spent), each card's
  suffix from `GET /api/banking/v1/cards/{cardId}` (`primaryAccountNumberSuffix`), then
  `…/cards/{cardId}/transactions` (both undocumented; one request of ≤ 500, no paging: 422),
  `mapCardTransaction`: day = `transaktionDate`, payee the merchant line, accountRef = cardId;
  injected fetch, a timeout per request). Routes
  `routes.ts` (from `handleFinance`): `PUT/DELETE /finance/accounts/{id}/bank` (blank secrets
  keep the stored ones; saving resets the guards; `iban` or `card` (last 4 digits kept, 400 for
  both / fewer digits; a changed one restarts the history)), `POST/GET/DELETE …/bank/sync`,
  `POST …/bank/sync/tan`, `POST|GET|DELETE /finance/bank/sync` (*Sync All*: every linked account's sync,
  `{syncs}`; a guard's refusal becomes a failed sync); the account DTO's `bank` ({provider, iban, card, lastSyncAt, balanceCents,
  balanceAt}, from
  `listAccounts`' join); a linked account refuses `POST /finance/import` (409). Syncs are
  `fin_bank_syncs` rows (`queue.ts`: waiting → running → tan → done | failed, `step`, `tan`
  challenge, `tan_input` sealed until used, `result`; finished ones pruned after a day by
  `cleanup`), run by the worker's `runner.ts` `BankSyncRunner` (CAS claim + run token + a lease
  renewed every tick; cancelled / deleted rows abort it). **Lockout safety** (comdirect locks
  after 5 unconfirmed TAN challenges or 3 wrong TANs): validate and the TAN PATCH are never
  retried, a lost lease or a stopping worker marks the sync failed ("Interrupted"), never re-run;
  each challenge is counted before it is asked for, a confirmed TAN resets it, no sync starts at
  3 or after a refused login until the link is saved again. **One login, one TAN:** links with the same
  provider `loginFields` (comdirect: client ID + Zugangsnummer, `links.ts` `loginKey` / `linksOfLogin`) are one
  bank login: the runner never runs two of its syncs side by side (the next takes over the session, which
  every link of the login keeps: comdirect's refresh token changes with each use), the guards are counted,
  reset and set on all of them (saving one lifts them for all), and when one's login fails at the TAN or is
  refused the waiting others fail with `LOGIN_FAILED_MESSAGE` instead of asking again. Which days: later syncs from
  `synced_through` − 14 days but never before `synced_from`, the first of an account with
  transactions from its latest day on, of an empty one 2 years back (saving another IBAN / card /
  provider clears both; links synced before it existed got `synced_through` as their floor); on
  days up to `synced_from` a bank row with the day and amount of one of the account's other
  transactions (not a split's part) counts as that one, one to one, its own (same hash) first,
  else the one with its payee (`matchExisting`: a CSV file's last day isn't doubled). A **full
  sync** (`POST …/bank/sync {full: true}`, `fin_bank_syncs.full`; the user's explicit "import all
  transactions" after a CSV import) asks for `FULL_SYNC_DAYS` (10 years) back and matches the same
  way on every day fetched, but *adopts*: the matched transaction takes the bank row's import hash
  (its text, category, note, transfer and split stay), only unmatched rows are added, the
  account's other transactions from the bank's first row on are counted (`result.adopted` / `unmatched`) and left
  alone; adopted rows become `source` bank, so the account's manual / csv rows in the bank's
  days are the ones to look at; `synced_from` becomes its first day. With the statement's
  `balanceCents` (and rows) a full sync also sets the account's `opening_cents` (`setOpening`,
  `result.openingCents {from, to}`; a normal sync never does): the bank's balance minus the sum of
  its rows, minus the account's transactions (not split parts) before the bank's first day —
  from the bank's rows, not the account's sum, so leftover CSV duplicates don't skew it; the
  balance is the bank's from its first day on, and today's once the "Not from the bank" rows in
  its days are deleted. A comdirect card gives only its newest 500 rows: when
  there are more, `BankStatement.from` says from which day they're complete (the oldest booking
  day's rows dropped, and those bought before `from`, so the opening balance adds up). Import through `importTransactions`
  (shared with the CSV route, autoTransfers on); hashes
  `"bank|<provider>|<bank account id / cardId>|<reference>"`, rows without a reference by
  `importHashes`; a card's Visa-Kartenabrechnung pairs with the Girokonto's debit by
  autoTransfers. Tests: the fake comdirect `lib/test/comdirect.ts` (accounts and cards). App:
  `FinanceAccountEditor`'s Bank connection section (`FinanceBankProvider`: the providers and their
  fields; one field "IBAN or card number"; "Balance differs: Bank … · Ohana …" when the link's
  `balanceCents` isn't the account's balance; after *Import All* the opening field takes the new
  value), `FinanceIntake` (pure: Import CSV, not while a linked account is shown, and one sync: *Sync All
  Accounts*, with a single linked account that one's; one of several is synced from its row in Settings → Finance,
  context menu and leading swipe; with Scan Receipt first they're the iPad toolbar's
  *Add from* menu and the import section of More on the iPhone and the Mac (whose toolbar has the view
  picker beside the title and the list's search field only on Transactions, or the buttons didn't fit);
  `FinanceBankSyncAllSheet` lists each account's state under the one TAN, an older server's accounts one
  after the other; the CSV sheet leaves linked accounts out; an import always
  remembers its format and sorts into categories, no toggles), `FinanceBankSyncSheet`
  (starts the sync, polls it every second: push / photoTAN / SMS TAN, then the CSV import's sort
  into categories once the sheet is gone, however it's closed; transfers and splits the server combines
  as it imports, so the page's menus only have *Sort into categories*, transfers left open are in *Worth a look*; `full`: the account editor's *Import All Transactions*, after a confirmation,
  shows the adopted / added / unmatched counts and "Opening balance set to …" (was …); the rows show their `source` as an icon,
  `FinanceSource`, and the list's Origin filter, `FinanceFilter.Source`, has "Not from the bank").
- **Assistant (`lib/assistant/`):** family-planner's `ai/*`. Tables
  `ai_settings` (keys sealed with `getSecretBox()`), `chats` (status, lease `run_token` /
  `run_until`, `stop`, JSON `context` / `activity` / `notes` / `usage` / `queue`, `rev`),
  `chat_items` (what the chat shows, by `seq`, with the `rev` it changed in), `chat_messages`
  (what the model gets, append-only, summaries among them) in `lib/db/schema/assistant.ts`;
  `store.ts` is the AI part of the `Store` (`DrizzleAssistantStore`, `ctx.assistant`; queue and
  item revisions in immediate transactions). Routes: `routes.ts` `handleAi(env)` (settings,
  models, test, categorize, letter, `GET /agent`: the family's Markdown instructions for outside
  agents, `POST /agent/token`: an agent token (any member; 403 with an agent token) and
  `agent.ts` `buildAgentPrompt`'s Markdown prompt holding it, `{token, expiresAt, prompt}`, the
  app's *Copy Prompt for AI Agent*) and `chat-routes.ts` (chats; they save the message and
  leave the chat running without a holder, then stream it from the database). **Turns run
  only in the worker:** `runner.ts` `ChatRunner.tick()` claims waiting chats (`pendingChats`,
  `claimChatNow`) and runs `chats.ts` `Runner` (the tool loop `chat.ts` `runChat` against
  `provider.ts`, items/messages saved as it goes, lease renewed, stop/delete noticed per
  tick). `prepareTurn` builds the instructions and tools; viewers and `allow_writes: false`
  get only the tools that read. Tools by module in `tools/` (`calendar.ts`, `events.ts`
  (cal_events), `finance.ts`, `meals.ts`, `appointments.ts`, `knowledge.ts`, `general.ts`, `web.ts`, registry
  `index.ts`; `runTool` turns `HttpError` / `AuthError` / `ZodError` into the model's
  `{"error"}`); a recipe's steps name the ingredients they use with
  their amounts (`save_recipe` `steps` [{text, ingredients}], `recipe-steps.ts`: by name, without an amount what the
  other steps leave; a step whose text stays keeps its own, changed ingredients keep their share; `get_recipe` shows
  them); every change returns undo steps (requests on the family API the client
  replays; meals' and appointments' undo routes are `lib/meals/family-routes.ts`
  `handleMeals` (`/meals/recipes/{id}`,
  `/meals/plan/restore` with `meal-plan/snapshot.ts`, `/meals/plan`) and
  `lib/appointments/family-routes.ts` (`/appointments/searches/{id}`); POST `/events` with
  `searchId` + `resultId` puts a booking back). `ToolContext` carries `userId` (the chat's
  user: the lib functions' `Actor`), `today`, `now` and `lookups` (Doctolib / Photon; tests
  fake them via `AiEnv.lookups`). The system prompt (`chat.ts`) lists the meal tags and the
  home address. **Reminders** (`tools/reminders.ts`, phase 10): the app sends the device's open
  reminders with each message (`reminders` in the chat context: lists, items, the family's shopping
  list id; `cleanReminders` caps it; each message replaces it, so without it the tools are off);
  `get_reminders` reads it, `edit_reminders` resolves ops against it and, like `ask_user`'s
  question, ends the step with a `kind: "reminders"` item the app shows as a confirmation card;
  the app applies the ops through EventKit and answers `POST /ai/chats/{id}/reminders`
  (`{id, applied, results, reminders}`), which becomes the tool's result (a new message instead
  marks it `skipped`). **Apple Calendar** (`tools/apple-calendar.ts`) works the same way: the
  `appleCalendar` context (the device's calendars and their events from a week back to 90 days
  ahead, `cleanAppleCalendar`; `ohana: true` marks the calendar the family syncs with),
  `get_apple_calendar`, `edit_apple_calendar` (add / update / delete, `span` this | future on an
  occurrence "id@day", `rrule` via `lib/calendar/rrule.ts`) → `kind: "calendar"` card →
  `POST /ai/chats/{id}/calendar`; the waiting-item code (`openEdit`, `waitingFor`) is shared by
  all of them. **Files and notes on the server** (`tools/knowledge-files.ts`, phase 14; offered with
  `ToolContext.filesOnServer`: the family has files there (`hasFiles`), or the app says `knowledgeFiles:
  true` in the context and has no folder linked): `list_knowledge_files` (all files, by name, by `tag`, *New*, the trash, with `versions` a file's history, with `tags: true` the family's tags (`listTags`);
  always as a viewer sees them, so left-out ones never; each file with its `people` by name), `change_knowledge_files` (no folders:
  rename, tag, people (whose a file is: members by name or id, `setDocumentPeople` as the edit view; undo: the
  `PATCH /knowledge/documents/{id}` of the people before, with `peopleEdited: false` when the card had given them), trash, restore, reviewed, restore_version, and family-wide add_tag {tag}, rename_tag {tag, name},
  remove_tag {tag}, color_tag {tag, color} through `lib/knowledge/tags.ts` / `tag-colors.ts` as the routes do (a tag nobody has: 404); ≤ 50 ops, all or none in one immediate transaction,
  undo steps on the family API in reverse order (a retag: each changed file's `PATCH {tags: before}`, the list's entry
  back by `POST /knowledge/tags`; a new tag: `…/tags/remove`), the result with `tags` after a tag op; `needConfirm` from 11 files to the trash
  or 11 files retagged in a call),
  `write_knowledge_notes` (the ops of `resolveNoteOps`, a note named by its name, a path's folders its tags
  after the given ones, text read from the blob, written at once with its text stored; undo: trash / the
  earlier version restored); the writing ones check the role again and
  refuse agents. `search_knowledge` takes `new`. **Notes in a linked folder** (`tools/notes.ts`; only while the files aren't
  on the server) like the calendar: the app sends `knowledgeFolder` (the
  family's folder id, when linked on the device) in the context; with it, the knowledge tools and
  writes `edit_knowledge_notes` creates Markdown notes (`path`, ".md" added) or changes a .md /
  .markdown / .txt one of a single page (by `documentId` or `path`: `content`, `append` or
  `replace` [{find, with}] each found once, and / or `tags`), resolved against the stored text
  (updates of one note merged; whole new text plus the stored `baseHash`) → `kind: "notes"` card →
  `POST /ai/chats/{id}/notes` (result ids are the paths). **Pages** (`tools/knowledge-pages.ts`,
  `view_knowledge_pages`, with `knowledgeFiles` (the item then has the file's `nodeId`) or `knowledgeFolder`, also with changes off): the model looks
  at a PDF's / image's pages as pictures (`pages`: numbers / "3-5" ranges; none: all, at most
  `pagesFor(contextWindow)` ≤ 30) → `kind: "pages"` item (`auto`: the folder's `ai_scans`, the app sends
  without asking; else its card's *Send Pages*) → the app renders them (`AssistantPagesRender`, ≤ 1600
  px JPEGs from the server's file or the linked folder), `PUT /ai/chats/{id}/pages?call=&page=` each (stored by
  `page-images.ts` under `MEDIA_ROOT/assistant/<familyId>/<chatId>/`, never served), then `POST
  …/pages {id, sent | declined | error}`: the tool result plus a user message of their own (first
  text `PAGES_HEAD`, `isPagesMessage`; compaction never takes it for the request) whose image parts
  are `media:<path>`, read into data URLs by the `Runner` only for the request (`withPageImages`);
  `viewOf` keeps every image of the newest message with images, older ones up to 8. The files go with
  the chat (DELETE, the chat limit) and `cleanup`'s `pruneChatFiles` sweeps folders of chats that
  are gone. **Chat limit** (`retention.ts`, migration `0038`): `ai_settings.chat_limit` (default
  `DEFAULT_CHAT_LIMIT` 50, `PUT /ai/settings` `chatLimit` 5–1000; viewers see it): each member keeps
  their newest chats in the family (`trimChats`: when they start one, and for everyone when the limit
  is saved; running chats stay); the app's Settings → Assistant → Chat history. **Photos** (`tools/photos.ts`, `chat-photos.ts`; both write, so editors only): `download_image` {url: a
  picture's, or a page's for its og:image; `fetch_page` lists a page's `images`} loads it with `net.ts` `fetchImage` (always
  `publicNet`, ≤ 10 MB, no SVG), draws it anew (`processOriginal`) and keeps it as `image_<id>.webp` in the chat's folder
  (≤ 50); `set_photo` {of: recipe | family | member, image: that id or "attached[:n]", a picture of the user's newest message with
  some} goes through the photos' own setters (members not with an agent token). Those delete the files they replace, so copies
  (`before_<id>…`) are made first; the undo step `POST /ai/chats/{id}/photo {undo}` puts them back under their old paths (409 once
  another photo is set, so several are undone last first). `pruneChatFiles` deletes both after 30 days. Change kinds
  `recipes` / `family` (the app reloads the household, the calendar and the account). **Suggestions** (`tools/suggestions.ts`): from a letter, school note or invitation (the
  app scans it and sends only its text, as a text attachment) `suggest_items` offers events
  (checked with `lib/calendar/events.ts` `checkEventFields`, so `POST /events` takes them),
  tasks and deadlines (Reminders, so only with the `reminders` context; `list` null = the
  device's default list) → `kind: "suggestions"` card, the user ticks which to add, the app adds
  them (events via `POST /events`, the rest through EventKit) and answers
  `POST /ai/chats/{id}/suggestions`; an unticked one is `{ok: false, declined: true}`. The
  letter scan's sheet gets the same items without a chat: `letter.ts`, `POST /ai/letter {text,
  today?, lang?}` (editors; one completion with the family's model, items checked one by one with
  `resolveSuggestion`, wrong ones dropped, tasks' `list` null; body `tags`: the user's existing
  tags) → `{ai, source?, items, filing}` (`filing`: title, date, whose it is, tags only of `tags`). **Memory** (`memories.ts`, `tools/memory.ts`): the family's standing
  instructions by module (`ai_memories`: `module` general | calendar | finance | meals |
  appointments | chores | knowledge, `text` 1–300, ≤ 50 per module; only modules the server has on).
  `GET /ai/memories[?module=]` (members), `POST` `{id?, module, text}` / `PATCH|DELETE
  /ai/memories/{id}` (editors; agent tokens may only read). `prepareTurn` lists them in the system
  prompt's "## Memory" (with ids), followed always; with the write tools the assistant offers new
  ones on its own (lasting rules and preferences the user states or implies, only from the user's
  own words) through `edit_memories` {ops: add | update | remove}, which writes nothing: a
  `kind: "memories"` card (resolved ops with `old`), the app applies the ticked ones through the
  REST routes and answers `POST /ai/chats/{id}/memories` (the suggestions' body). Categorize: with
  finance memories every candidate goes to the model, its usual category (`matchSimilar`) as an
  extra column, the memories first; rows it leaves open fall back to the similar match.
  `notify.ts` is the "assistant turn finished" notification (`RunnerEnv.turnEnded`
  from the `ChatRunner`; `chats.seen_at`, set every 15 s by a follower, says someone looks).
  `openrouter.ts` is what OpenRouter does differently (known by its host): `POST /ai/models` {baseUrl?, apiKey?, images?}
  → `{models, names, imagesOnly}` (`listModels`) asks it only for models that chat with tools, with `images` for its
  own list of image models; errors it reports after a 200, on the choice, fail the call with their code (`failedAnswer`).
  App: `AssistantModelPicker.swift` (`AssistantModelRow` in both model sections): the provider's models in a sheet,
  searched by id and name on the device (`AssistantModelList.shown`), what's typed usable as it is.
  `net.ts` refuses private addresses (`AiEnv.modelNet` may allow them for the endpoint with
  `services.aiAllowPrivateEndpoint`). `toolsFor` leaves out the tools of turned-off modules
  (`toolEnabled`). **Knowledge** (phase 12): `search_knowledge` / `read_knowledge` (with the card's `values`, as many as fit, `moreValues`, the document's `people`) /
  `knowledge_values` (`lib/knowledge/values.ts` `findKnowledgeValues`: the documents' values by name /
  group word beginnings, person, document, days (the value's own, else the document's), oldest
  first, with refs: how a value developed) (read-only,
  `needsKnowledge`: only with `ToolContext.knowledge`, i.e. `knowledgeForUser`: a member (viewers
  too), the module on, a folder or files on the server) give every passage a `ref` "k:<chunkId>"; the system prompt
  asks for `[[k:<chunkId>]]` after each statement from them; `requireKnowledge` re-checks the
  user's role and the module at run time. The refs a tool run returns (`ToolResult.refs`, those
  still in the result the model got) come with `tool_result` and are recorded in
  `chats.knowledge_refs` (migration `0023`); an imported history adds none (its knowledge calls
  stay, inert). The `Runner` checks each assistant item it saves (`sources.ts` `checkSources`,
  `RunnerEnv.sources` → `chunkSources`): U+E000 / U+E001 (the app's placeholders) go, markers
  (spaces inside allowed) are written `[[k:<id>]]` when recorded and the chunk is the family's,
  else taken out; the item gets `sources` (`ref`, `chunkId`, `documentId`, `name`, `path`, `page`,
  `quote` = the whole chunk, `excerpt` ≤ 300 chars of it: `excerptOf`, the 1–3 sentences sharing
  most words with the statement before the marker, or a matching card fact's quote, else the
  first sentence). Only the saved copy is checked (the streaming text keeps half-written
  markers); the model's messages keep the raw text; imported chats' items lose their markers. Tests use
  `lib/test/assistant.ts` (fake fetch + `lib/test/mock-ai/`, a ticking `ChatRunner`; `index.ts` the
  chat and its commands, `tool-results.ts` what it says after a tool, one file per feature's prompt:
  `finance.ts`, `meals.ts`, `letter.ts`, `knowledge.ts`, `health.ts`, shared `reply.ts`);
  `npm run mock-ai` serves the mock for trying it out.
- **Secrets (`lib/secrets.ts`):** `SecretBox` (port of family-planner's): AES-256-GCM,
  `v1:<base64 iv+ciphertext+tag>`, keyed by `ENCRYPTION_KEY` or else HKDF(`AUTH_SECRET`,
  info "ohana-secrets"). `getSecretBox()` for channel tokens / SMTP passwords, the AI / search keys and the server settings' secrets (the backup's S3 secret and encryption key). Stored secrets never go back to the browser: DTOs say `hasToken`, a blank field on
  edit keeps the stored value.
- **Notifications (`lib/notifications/`), family-wide:** `notification_channels` (Pushbullet,
  Pushover, Telegram, email/SMTP, ntfy; `token` sealed). `channels.ts` CRUD (editors),
  `notifyFamily(db, familyId, message, { channelIds?, send? })` in `index.ts` sends to the
  enabled channels (`channelIds: []` = none, omitted = all); a failing channel is logged and
  counted, never thrown. `send.ts` holds the network senders (untested); `locale.ts` picks the
  family's language (its longest-standing editor's). **ntfy** (`NTFY`): `target` is the topic
  URL (`validNtfyTopicUrl`), `token` an optional access token; `ntfyRequest` builds the publish
  request (title RFC 2047-encoded when not ASCII). Set up in the app (Settings → Household).
  `notifyFamily`'s `app` option (`true` or `{ userIds }`) also pushes to the members' app
  devices (`lib/push`); `notifyEvent` passes the pref's `app`, `notifyRun` the search's
  `notifyApp`, the assistant's turn notification only the chat user's devices.
- **Push to the app (`lib/push/`, `relay/`, phase 9):** APNs needs the app developer's key, so
  every server sends through fa-krug's relay (the setting `services.pushRelayUrl`, default
  `https://ohana-push.fa-krug.de`, empty = off; `GET /api/v1/server` `push: { relay } | null`).
  The app registers its APNs token with the relay (`POST /v1/register` → sealed `relayToken`),
  then `PUT /api/v1/me/push` (`lib/push/app-routes.ts`, on the account router) gives the server
  the relay token and a per-device AES-256 key; `push_devices` (one per API token, cascade: sign
  out removes it; both secrets sealed; `muted_family_ids`). `deliver.ts` `pushToFamily` seals
  `payload.ts` `{v, title, body, path, familyId, event, badge, badgeTomorrow}` per device (12-byte IV + ciphertext +
  tag, base64 = CryptoKit's combined box; shortened to 3000 bytes), opaque collapse ids
  (hash of key + `Message.collapseKey`), sends through `relay.ts` (`RelayClient`, injected in
  tests as `push`/`relay`); `gone` / `invalid` deletes the device (the app registers again at
  start). Prefs: `notification_prefs.app`, `appt_searches.notify_app` (both optional in input:
  an older app keeps them). **Badge:** the app icon's number is the account's open chores already
  due (today's from their time, else from when their part of the day starts in the family: the
  morning's from the morning on) plus the overdue single ones, assigned to it or subscribed, in its
  families but those the device muted (`lib/chores/badge.ts` `choreBadge`, wall clock
  "YYYY-MM-DDTHH:MM", 0 with chores off); `pushToDevices` puts it in every payload (server-local
  clock) with the moments it changes until the end of tomorrow (`choreBadges`, `badgeSteps [{at,
  count}]`, ≤ `MAX_BADGE_STEPS` 16) and the number from midnight (`badgeTomorrow {day, count}`, for
  older apps), `GET /api/v1/me/badge?today=&time=` (the device's clock) → `{count, tomorrow,
  steps}` (`lib/push/app-routes.ts`).
  **Changed files** (phase 14, `files.ts`, `file-devices.ts`): `PUT|DELETE /api/v1/me/push/files
  {relayToken, domains: {<familyId>: <domainId>}}` (one per API token; `push_file_devices`,
  `push_file_domains.pushed` = the "<epoch>.<change>" last told) registers the File Provider extension's
  token, whether or not notifications are on. Nobody calls the push: `FilesPushRunner` compares
  `kb_files_state` with `pushed`, waits for 3 s of quiet (30 s at most), tells every domain of the
  family's current members, retries with backoff. Nothing but the random domain id is sent.
  Relay tokens have a kind (`alert` | `fileprovider`, sealed in the token, none = alert): a
  `fileprovider` one takes only `{domain}` (push type `fileprovider`, topic `….pushkit.fileprovider`,
  priority 5), counted apart from alerts. The relay has to be updated before an app that uses a new kind; a relay that refuses file pushes (400) is asked again hourly, said once.
  `relay/` is its own Hono service (stateless, AGPL, image
  `ghcr.io/fa-krug/ohana-relay`, `.github/workflows/relay.yml`, which also redeploys fa-krug's, tests with a fake APNs client;
  `relay/README.md` has the protocol). App: `Core/Push/` (`PushNotifications`: enable / renew
  at start / mute / test, tap → `AppModel.open`; `PushPayload` + `PushKey`, shared with the
  `OhanaNotificationService(-macOS)` extension targets, which decrypt with the key from the
  shared Keychain group, set `content.badge` and schedule `badgeSteps`), `AppBadge` (asks
  `/me/badge` with the device's clock at launch, on becoming active, on `NSCalendarDayChanged`,
  after `didChange(.chores)` and a mute; clears it in the demo / on sign out; only while
  `badgeSetting` is enabled; later: `BadgeSchedule` (shared with the extensions) schedules a
  badge-only local notification for each step (fixed identifiers, replaced as a whole; an older
  server's `tomorrow` at midnight), and on iOS an app refresh task (`OhanaApp`'s
  `.backgroundTask(.appRefresh("de.fa-krug.Ohana.badge"))`, `UIBackgroundModes` fetch,
  `BGTaskSchedulerPermittedIdentifiers`) from 00:05 asks the server again and schedules the next; the same job imports the families' inboxes, every 2 h at the earliest with one chosen), `App/AppDelegate.swift` (the APNs token), `Shell/PushSettingsSection`,
  `OhanaPushRelay` in the Info.plists; `PUSH_FALLBACK` is the relay's visible fallback string.
- **Appointments (`lib/appointments/`)**, port of findmyappointment: `doctolib/` (JSON client,
  profile cache), `jameda/` (HTML client, offline term list), `sources/` (fan-out, dedup,
  ignore keys), `pipeline.ts` (`runPipeline`: never throws once the run exists; per-provider
  failures are skipped, a failed source fails the run), `notify.ts` (notify only on change,
  or with `notifyOnlyEarlier` against `earliestSeen`, advanced only after a successful send;
  deep links to `/f/<id>/appointments/<searchId>[/slots/<resultId>]`), `searches.ts` (CRUD,
  ignore, `requestRun`), `serialize.ts`, `scheduling.ts` (interval + jitter, cron matcher).
  Every outbound request has a timeout (`http.ts`). **Scheduling lives in the worker**
  (`tasks.ts`, `runner.ts`): `dueSearches` + `claimSearch` (a compare-and-swap UPDATE that
  takes a lease `locked_until`, clears `run_requested_at` and advances `next_run_at`, so no
  search runs twice), `runClaimed` (pipeline → notify → re-anchor → release), runs are started
  without awaiting (max `advanced.apptMaxConcurrent`); stale RUNNING runs are marked interrupted at
  start, runs older than 30 days pruned daily. "Run now" only sets `run_requested_at`. Tables
  `appt_*` (`lib/db/schema/appointments.ts`); the family's home address (`families.home_*`,
  `lib/families/home.ts`, Photon-geocoded) gives the distance on the slot page. App routes in
  `lib/appointments/app-routes.ts`; autocomplete routes in `http/api.ts` (members; API token).
- **Schema files:** `lib/db/schema.ts` holds accounts + families and re-exports one file per
  module from `lib/db/schema/` (`notifications.ts`, `appointments.ts`, `finance.ts`,
  `meals.ts`, `connections.ts`, `chores.ts`, `digest.ts`, `knowledge.ts`,
  `assistant.ts`, `holidays.ts`, `health.ts`, `backup.ts`, `push-files.ts`).
- **Chores (`lib/chores/`):** table `chores` (`lib/db/schema/chores.ts`): title, note, assigned to
  one account (`assignee_user_id`) or person (`assignee_person_id`) of the family or nobody, `day`
  (the due day / a series' first), `time` ("HH:MM" or null), `part` (morning | day | evening; a
  time decides it by the family's day parts), `rrule` (null = once; events' `lib/calendar/rrule.ts`),
  `done_at` / `done_by_id` (single chores); `chore_completions` (a repeating chore's ticked
  occurrences), `chore_subscribers` (who gets its notification), `chore_notified` (occurrences
  notified), `chore_day_parts` (per family, when morning / day / evening start, "HH:MM" in order,
  no row: 07:00 / 12:00 / 18:00; `day-parts.ts`: `getDayParts`, `setDayParts` (re-parts the
  family's chores with a time), `partOfTime`: before `day` morning, before `evening` day). `chores.ts`
  (CRUD, `nextDue`, `choreAgenda`), `routes.ts` `handleChores` (`GET/POST
  /chores?today=` (GET with `dayParts`), `GET / PATCH /chores/day-parts` (editors change; the
  fields given), `GET /chores/agenda?from=&to=&today=` (by day, items by part then time, plus
  the open single chores before today as `overdue`; ≤ 62 days), `GET/PATCH/DELETE /chores/{id}`,
  `POST /chores/{id}/done {done, day}` (day: the occurrence of a repeating one), `POST
  /chores/{id}/subscribe {subscribed}`; members read and subscribe themselves, editors change
  (`subscriberIds`, default the creator), viewers may tick off their own; POST takes an optional
  `id` so the assistant's undo brings a chore back under its id, never `agenda` / `day-parts`). `notify.ts`
  `choreNotifications` (worker, every tick): an occurrence due (its time, else when its part starts
  in the family, server-local) within the last 3 h, not done, not notified → push to its
  subscribers' app devices only (`notifyFamily` with `channelIds: []`), path
  `/f/{id}/chores/{choreId}?day=`. Accepting a person's invite moves their chores to the account;
  removing a member unassigns theirs and drops their subscriptions. Assistant tools
  `tools/chores.ts` (`get_chores` (with `dayParts`), `add_chore`, `update_chore`, `remove_chore`,
  `set_chore_done`, `set_day_parts`, undone by a PATCH of the old ones);
  search kind `chore`.
- **The family's files (`lib/knowledge/files/`, phase 14):** the documents themselves are on the server
  (`GET /api/v1/server` `files`: the app's switch between its two modes). Tables (migration `0042_files`):
  `kb_nodes` (files, every one directly in the family's root row, which has no parent, is kind `folder`
  and is made on first use by `rootOf`: **no other folders**, tags sort the files; `name_key` unique among
  the untrashed files, `names.ts`; `trashed_with` = the file's own id in the trash; *New* = `imported_at`
  without `reviewed_at`),
  `kb_versions` (earlier contents; both tables with who wrote the contents and when, `written_by_id` /
  `written_at`, migration `0046_files_author`: null for older ones; `set null` with the account),
  `kb_node_tombstones`, `kb_files_state` (`epoch`, `change`,
  `pruned_change`). **Blobs** (`blobs.ts`): `MEDIA_ROOT/files/<familyId>/<2>/<sha256>`, one per content;
  received into `.tmp/`, hashed, fsynced, then renamed *inside* the immediate transaction that writes the
  row (`placeBlob`), deleted only inside one that just found no row needing it (`collectBlobs`): never
  touch one outside these. The app trashes the original on the server's word, so that word must be
  true: contents sent again always replace those there, `lookup` / `hasBlob` want the whole
  size, the database is `synchronous = FULL`, orphans wait 30 days, folders of unknown families are left alone.
  **Changes** (`changes.ts`): every write gives each node it touched the next number (`bumpNodes`, a
  document left out or back in too), in the same transaction; a new
  write path must do so, or Finder and the pushes never hear of it. `GET …/changes?since=` continues an opaque
  anchor (epoch, change, role); 410 (read everything anew) for another epoch or role, or one older than the
  tombstones left. `renewFilesEpochs` after a restore; `watermark.ts` notes the state in
  `files-state.json` beside the database and notices at the server's start that an older database was put in
  place: new epochs, and contents it doesn't know become *New* files tagged "Recovered" (`recover.ts`).
  **Folders from before** (`flatten.ts`): `flattenFolders` at the server's start (`http/index.ts`, after
  `checkFilesState`, whose epoch comparison the new epochs would trip, then the state noted at once): per
  family with folders, one immediate transaction: files below a folder go to the root, the folders' names
  (top first) after their tags (`withFolderTags`: case ignored, the tags' spelling first), a taken name
  numbered in path order (root files keep theirs; trashed ones keep theirs), one trashed with its folder
  trashed on its own since the folder's `trashed_at`, documents follow, folders deleted, the family's
  epoch renewed (`renewFilesEpoch`: every device reads anew); a no-op once there are none. Routes make no
  folders: `POST …/folders` is 400, upload's `parentId` is ignored (400 for a file's id) and its
  `folder` (older apps' inbox, the linked folder moving) becomes tags, PATCH / the trash's undo body take
  only the root as `parentId`.
  **Writes** (`store.ts`): immediate transactions (or inside the one given: the assistant's), `addFile`
  (`ifNew`, `rename`, `source` inbox | folder), `replaceContents` (409 `FileConflict` with the item unless
  `base` is the current hash; the old contents become a version), `restoreVersion` (the restored ones are
  the newest, written by who restored; those before become a version, so it undoes itself), `patchNode` (a rename counts as
  reviewed), `trashNode` / `restoreNode` (back to the root, a number for a taken name) /
  `purgeNode` (only from the trash). `cleanup.ts`: trash and
  versions 30 days, tombstones 90. **Documents** (`entries.ts`): each file has one `kb_documents` row
  (`node_id`) whose path, name, tags, hash follow it; `reader` 0 (`UNREAD`) = no device has read it: pending, but not
  the worker's. `GET …/unread?reader=` is what an editor's app should read (also PDFs / images an older
  reader read, and with `aiScans` those not `scans_checked`), `PUT …/items/{id}/text` stores it
  (`storeText`, shared with the folder's upload). `kb_documents.trashed`: filter it wherever documents are
  listed, searched, counted or worked on. **Attaching** what a linked folder already had: a new file with the
  hash of a document without a node takes that document over (id, text, card, person, left out);
  `source=folder` also by its very path when the contents changed (text and card go); `POST
  …/folder-moved` drops the folder's documents whose file was gone before. `items.ts` is what the API
  answers (`versionsOf`: `{current, versions}` with `author` by `familyNames`, null for who isn't in the family; every
  item's `people` [{id, name}]: its document's, by `familyNames`, which Finder shows as tags); **People in Finder**
  (`finder-tags.ts`): `PATCH …/items/{id} {finderTags}` (never with `tags`) is the list as Finder shows it, split by
  `splitFinderTags` (case ignored): a current tag's name stays a tag, a current person's name keeps them, another
  member's adds them, the rest are new tags; people missing from it go (`setDocumentPeople`, edited, only when they
  change; a trashed file takes only the tags); `PUT …/upload?finderTags=` the same for a new file (members named
  become its people, after a taken-over document's; `tags` then ignored: the app sends both, so an older server keeps them as tags). The triggers of `drizzle/0052_file_people.sql` bump a file whenever a
  `kb_document_people` row of its document changes, and a person's or account's name change touches those rows, so
  the changes feed tells the devices; **viewers never see what is left out** (`visible`, `visibleNode`: not listed, 404, `deleted` in the
  changes). Routes `routes.ts` (the list at its top; GET members, the rest editors, agents GET only);
  contents ≤ 100 MiB (the app stops at 100 000 000 bytes), always an attachment, `Range` / ETag; 422 wrong
  hash, 507 disk full (`diskFull`). `http/index.ts` gives a request 30 min. A deleted family is marked in
  `deleted_families` until its folders are gone (`finishFamilyDeletions`).
- **Backups (`lib/maintenance/`):** `backup.ts` writes the nightly database copy to `backups/`.
  **S3** (`s3/`, the settings' `backup.s3`, off without them, half a setup is recorded as an error; read at
  every tick, another target starts a full run): `S3BackupRunner` every slow tick, one run at a time: files of `MEDIA_ROOT` the bucket doesn't have (`backup_objects`
  remembers; not `knowledge/`, `assistant/`, `variants/`, hidden, `.tmp`), then the newest nightly copy or, when files changed and the last
  went up over an hour ago, one made now (`copies.ts`), always chosen before the files are listed and sent after them.
  A full run (start, new nightly copy, daily) compares with the bucket and prunes: gone here for 30 days and
  in no kept copy (`backup.keep` nightly, 5 between). `missing.ts`: what the database has but the disk
  doesn't is never "gone" but fetched back; an empty media folder (an unmounted disk) is an error.
  `crypto.ts`: AES-256-GCM in chunks, per-object key, names hidden by HMAC, a folder per key
  (`encrypted-<key id>/`). `client.ts` / `sigv4.ts`: own S3 client over fetch (no SDK). `problem.ts`: what
  members may read (`GET /knowledge/status` `backup`: `backup_state.problem`, a code with its numbers the app
  puts into words, `KnowledgeProblemText.swift`, and `error`, the same as an English sentence for older apps) has no path,
  id or address; the log has them. `check.ts`: the admin's connection test (put, get, list, delete one object;
  `connectionProblem` adds `key_refused`, `no_bucket`, `wrong_region`); `status.ts` `backupStatus` (members'
  `/knowledge/status` and `GET /admin/backup`). `restore.ts` (`scripts/restore-s3.ts`: the storage from flags,
  `BACKUP_S3_*` (read only there) or questions, secrets without echo): only into a folder without a database, the
  database gets its name last, hashes checked, epochs renewed, unknown contents tagged "Recovered". A new
  folder under `MEDIA_ROOT` is backed up unless it's in `TEMPORARY_FOLDERS`; a new column with a path into it
  belongs in `missing.ts` `PHOTOS`. Tests: a fake bucket, `lib/test/s3.ts`; files: `lib/test/files.ts`.
- **Knowledge base (`lib/knowledge/`, phase 12):** the index of the family's documents: their text,
  search, cards. The files are on the server (above, `kb_documents.node_id`) or, with an older app or
  a folder not moved yet, only in an iCloud Drive folder the app reads (no `node_id`; everything below about
  the folder, the manifest, `missing` and `PUT /knowledge/documents` is only about those: the manifest
  neither finds, moves nor misses a document with a node, and doesn't ask for a file the server has). Tables
  (`lib/db/schema/knowledge.ts`): `kb_folders` (one per family; its id goes into the folder's
  marker file; a family with files on the server has one too, for `ai_scans`), `kb_documents` (folder + `path` unique without a node: NFC, "/"-separated, no hidden or ".."
  parts; `name`, `tags` JSON, `size`, `mtime` ms, `hash` SHA-256, `pages`, `text` the uploaded
  pages as JSON, `status` pending | ready | failed | missing | excluded, `error`, the card
  `summary` / `facts` / `keywords` / `doc_date` / `person_*` (the card's guess only; invite acceptance and member removal handle it as
  chores' assignee) / `people_edited` (an editor set the people: a card no longer changes them) / `card_status` pending | ready | failed | none / `card_error`, `indexed_at`,
  `missing_since`, the worker's leases `run_token` / `run_until` / `attempts` and `card_run_token`
  / `card_run_until` / `card_attempts` / `card_retries`), `kb_chunks` (integer id = FTS rowid and the source ref `k:<id>`, `seq`, `page`,
  `text`) with `kb_chunks_fts` (FTS5, external content, `unicode61 remove_diacritics 2`, kept in
  step by triggers: hand-written SQL at the end of `drizzle/0025_knowledge.sql`), `kb_document_people` (whose a document is,
  what is shown, filtered and searched: document, `user_id` | `person_id`, `position`; while `people_edited` is off the
  trigger `kb_documents_card_person` (hand-written in `drizzle/0050_document_people.sql`) makes them the card's person
  whenever `person_*` changes (since `0052`; `setDocumentPeople` leaves the same people's rows alone); invite acceptance moves a person's rows to the account, member removal deletes theirs;
  every change of a row bumps the document's file, `0052`). `routes.ts`
  `handleKnowledge`, **members read (the GET routes), editors change: viewers get 403 on every
  other method and never see excluded documents** (not listed, `status=excluded` 403, 404 by id): `GET/POST
  /knowledge/folder` (created on first use; `{replace: true}`: a new id, the old folder's documents
  deleted; `last_manifest_at` / `_device`: the last non-empty manifest, the device name cut to 100),
  `GET /knowledge/status` (folder, `counts` by status, `files` {count, bytes, trashed, unread, new}, `backup`
  {configured, lastAt, databaseAt, pending, error, problem}, `chunks`, `cards`: the family's AI set up and
  the assistant on, `cardCounts` {ready, outdated (no keywords), pending, rewriting (pending with
  the earlier card still shown), failed}: `countCards`), `POST /knowledge/cards {all?}` (202
  `{queued, cardCounts}`, `rewriteCards`: the outdated and failed cards, or all, back to pending
  keeping their summary / facts / keywords until the new card is written; 409 without the family's
  AI; agent tokens 403), `POST
  /knowledge/manifest {folderId, device?, files: [{path, size, mtime, hash | null, tags}]}` → `{upload: [path]}`, `PUT /knowledge/documents {folderId, path,
  hash, size, mtime, tags, pages}` → 202 `{id, status}` (≤ 2000 pages, ≤ 2 MB of text, else 413),
  `GET /knowledge/documents?q=&tag=&folder=&person=&status=&new=&cursor=&limit=` (newest first by the day it's
  filed under: a date the name starts with, else `doc_date`, else `mtime`'s; excluded ones only with `status=excluded`; DTOs carry `cardStatus`, `nodeId`, `isNew`, `unread`, `keywords`, `people` (in order), `peopleEdited`, and `person` = the first of `people` for older apps; `person=` matches any of them), `GET /knowledge/documents/{id}`
  (card: `facts` `[{text, quote, chunkId, page}]`, `chunks`), `POST …/{id}/card` (202: the card
  made again; 409 unless ready with text; DTOs carry `cardError` when failed), `POST
  …/{id}/reindex`, `POST …/{id}/exclude {excluded}`, `PATCH …/{id} {people: [member id], peopleEdited?}` (≤ 20, sets
  `people_edited`, `false` only for the assistant's undo; also for linked folders' documents), `GET /knowledge/tags` (`listTags`: the documents' tags, then
  the family's list's that none carries, count 0), `POST /knowledge/tags {tag}` (201 added to the list, `kb_tags`, migration
  `0051_family_tags`: name + lowercase `name_key` unique per family; 200 when the family has it, listed or used, case ignored),
  `POST /knowledge/tags/rename {from, to}` and `…/remove {tag}` → `{tags, changed, kept}` (`tags.ts` `retagFamily`, shared with
  the assistant: `files/store.ts` `retagNodes` on every file carrying it, the trash too, in one transaction, documents follow,
  files bumped; renamed onto a tag a file has already, case ignored, it merges; the list's entry, case ignored, renamed, or
  deleted when `to` is listed already / on remove; `kept`: linked folders' documents still carrying it, which only their
  device changes), `POST /knowledge/tags/color {tag, color}` (`tag-colors.ts`, migration `0054_tag_colors`: `kb_tags.color`,
  Finder's palette gray | green | purple | blue | yellow | red | orange, null none; a used tag colored gets an entry; every
  file carrying it, case ignored, bumped; a renamed tag keeps it, merged the target keeps its own or takes it; `listTags`
  answers `color` when set, file items `tagColors {tag: color}` when any; PATCH items / upload `tagColors`: Finder's colors,
  taken only for the file's tags the family hasn't colored, `adoptTagColors`). A file in the trash takes a tags-only PATCH (the undo of a retag), nothing else. The manifest
  (`manifest.ts`, the device's complete list): same hash → tags / size / time in place; another
  hash → upload; a new path with the hash of a document whose path is gone → that document moves;
  documents not listed get `missing_since` and turn `missing` (since then) only when a manifest
  `MISSING_GRACE_MS` (1 h) later leaves them out too: iCloud Drive takes files off the disk for
  minutes while it syncs, and listed again they're simply back (an excluded one keeps its status
  with `missing_since`); `hash:
  null` (not hashed, e.g. not downloaded) → a known path is present (tags only), an unknown one
  ignored, never uploaded or moved; an
  empty manifest changes nothing (a folder the device can't read). An upload with the same hash is
  a no-op (a missing document comes back), unless it brings text to one stored without any; new
  text deletes the chunks and card at once. Status rule (`documents.ts`): ready ⇔ `indexed_at`
  set, failed ⇔ `error`, else pending; a missing document listed again gets its status back from
  that (`restoredStatus`). Whatever makes a document pending again (new text, reindex, un-exclude,
  back from missing) clears the lease and `attempts`. `runner.ts` `KnowledgeRunner` (worker, like
  the `ImportRunner`; `advanced.knowledgeMaxConcurrent`, 2): claims pending documents by CAS + run token,
  `chunk.ts` `chunkPages` (about 1 000 characters at paragraph / line / sentence boundaries, at
  most 1 500, never across pages), writes chunks + ready (or failed) in one immediate transaction
  that checks the token; a lost run runs once more, then is failed. New chunks (and new text,
  reindex, un-exclude: `CARD_RESET`) empty the card, `card_status` pending (none without chunks).
  `card-runner.ts` `KnowledgeCardRunner` (same pattern, `advanced.knowledgeCardConcurrent`, 1; off without
  the assistant) claims ready documents with a pending card only of families whose AI is set up
  and whose folder has `ai_scans` on (`card.ts` `cardsOn`, status `cards`; always on since migration
  `0048`: new folders are made with it, `PATCH /knowledge/folder {aiScans}` of older apps leaves it on (`keepAiScans`);
  it is no consent) and an editor allowed the documents to go to the AI (below), round-robin: one per family at a time, new cards (no summary yet) before
  rewrites, then the family with the oldest waiting document first; it runs `card.ts` `makeCard` (one completion with `documentsModel`, the family's
  language and `familyNames`; name, path, tags and the text by page "[Page n]", cut at 30 000
  characters, between `<document>` delimiters escaped inside, the prompt saying it is data; zod-checked
  JSON summary / date / person / ≤ 12 keywords (search words: what it is, synonyms, the family's
  and the document's language; `cleanKeywords`; migration `0034`, older cards have none) / ≤ 12 facts /
  every value the document reports (`values`, column `card_values`, migration `0037`, ≤ `MAX_VALUES`
  200: lab results, grades, readings, a statement's figures, each `{name, value, unit, range, group,
  date, note, chunkId, page}` as written; `cleanValues` / `findValue`: the value at word edges, a
  number not inside a longer one, spaces beside signs ignored, with its name in the same chunk or
  near the boundary of the one beside it; unit / range / group / note kept only when the text has
  them; older cards have none and count as `outdated`); `findQuote`: each quote ≥ 3 words and ≥ 15 characters,
  at word boundaries, in a chunk or across two consecutive ones (NFC, whitespace runs, case,
  typographic quotes ignored); a quote under ¼ of its fact and under 25 characters is a scrap;
  dropped facts are logged; the stored quote is the document's wording); the write checks status
  ready, same hash / `indexed_at` and its card token. Failures → `card_status` failed +
  `card_error`; temporary ones (`TemporaryCardError`: `UpstreamError` 408 / 429 / 5xx, timeouts,
  network) wait 5 min / 30 min / 2 h (`card_run_until` without token = not before, `card_retries`),
  the 5th fails. Saving the AI settings (`PUT /ai/settings`) resets the family's failed cards
  (`retryFailedCards`). The mock AI answers the card prompt from "Date: / For: / Fact: / Shout: /
  Invent: / Keyword: / Value:" lines.
  **Reader version and scans** (migration `0032`): `kb_documents.reader` (the app's
  `KnowledgeText.readerVersion` for PDFs / images, else 1; manifest entries and uploads carry
  `reader`): a manifest entry with the same hash and a newer reader is asked for again; an upload
  with the same hash and identical pages only bumps it (card kept), different text with a newer
  reader or `reread: true` (the app's *Read Again*) replaces it. Any text replaced deletes the page
  scans and `ai_pages`. **Consent for the documents** (`consent.ts`, migration `0057`): nothing of the
  knowledge base goes to the AI until an editor agreed, naming the provider: `PUT /ai/documents {allowed,
  host}` (409 for another host; not agent tokens), `ai_settings.documents_consent_*`, valid only while the host
  is `base_url`'s. Whatever sends documents asks `documentsAllowed`, right before the request too: cards,
  scans, all knowledge tools; `lib/assistant/documents.ts` leaves out of a chat what it read before.
  Withdrawing or another provider deletes open scans and drops running cards. `GET /ai/settings`
  `providerHost`, `documents` {allowed, at, by}; status `aiConsent` {needed, allowed, host}.
  **Page scans** (`kb_folders.ai_scans`, always on since `0048`; status `scans` =
  the AI set up, the assistant on and an editor's consent, `aiScans` = the folder's, true once there is one): `PUT
  /knowledge/documents/{id}/pages/{page}/scan?hash=[&force=1]` (a JPEG ≤ 4 MiB, ≤ 20 open per
  document; 409 stale hash / excluded / missing / scans off / setting off without `force`; agent
  tokens 403 here and on the PATCH) stores the picture under `MEDIA_ROOT/knowledge/<familyId>/`
  and a `kb_page_scans` row (`scans.ts`, `scan-files.ts`); the worker's `KnowledgeScanRunner`
  (`scan-runner.ts`, `advanced.knowledgeScanConcurrent` 1, the card runner's pattern and backoff; not
  forced ones only while the setting is on) sends it with the device's OCR text as a hint to the
  family's model (`transcribe.ts`: the page as Markdown, tables as tables, `[?]`, the page and hint
  are data) and replaces that page's text: `ai_pages` gets the page, the document pending again with
  `CARD_RESET`; the picture is deleted when done, failed (the OCR text stays), its text replaced or
  after 7 days (`pruneScans`). The card runner waits while a document has open scans. DTOs:
  `aiPages`, detail `scans` [{page, status, error}]. The mock AI answers the transcription prompt
  (a "Transcribe: <x>" line in the hint, else a fixed table). While the scans are on and can run,
  the manifest asks once more for a same-hash entry with `reader` ≥ 2 whose document isn't
  `scans_checked` (migration `0033`; the upload's `scansChecked`, kept once set for the same file).
  Read-then-write transactions
  here are `{ behavior: "immediate" }` (WAL with the worker writing). `search.ts`
  `searchKnowledge(db, familyId, query, {limit, tags, folder})`: each word matches a word's
  beginning, in a chunk's text (FTS, quoted prefix terms) or its document's description (path,
  tags, card summary and keywords, folded in JS: a scanned timetable is found as "Stundenplan" by its name);
  passages covering every word, else the most; then documents whose path / tags hold more words
  first, of those the newest (`doc_date`, else `mtime`), then bm25; a document found by its
  description gives its passage with the missing words, else any, else its first; chunks of ready
  and pending (a reindex keeps them findable) documents → `{chunkId, documentId, name, path, page,
  text, snippet, date, summary}` (`search_knowledge` passes `date` on, and a document's `summary`
  with its first passage; its description and the prompt say to
  go by the newest version). `cleanup.ts` deletes
  documents gone for 30 days. `sources.ts`: `knowledgeForUser` (who gets the assistant's
  knowledge tools), `chunkSources` (the cited chunks with their card facts) and `excerptOf` (see
  Assistant). `reasons.ts`: every fixed sentence the runners store as an `error` (`REASON`) and its code, derived when
  answering (`problem`, `cardProblem`, the scans' `problem`: `{code, detail?}`; `detail`: the AI provider's own words), which the
  app says in its language (`KnowledgeProblemText.swift`); a new sentence gets a code there. The
  family search (`searchFamily`, `knowledge: true` for every member) has the kind `knowledge`: documents
  (not excluded) by name, folder, tags and their best FTS passage (one per document, `page`,
  `snippet` without the `**` marks), every word required as for the other kinds.
- **Health (`lib/health/`, phase 13):** check-ups and vaccinations worked out from the birthdays
  (nothing to set up). `schedule.ts` (pure, browser-safe; `SCHEDULE_AS_OF`): the G-BA check-ups
  U1–U11, U7a, J1, J2 (ages from the Richtlinie's months / weeks / days *of life*: the 21st month is
  age 20 months; `until` its tolerance; U10, U11, J2 `notAlwaysPaid`), the STIKO calendar for
  children **by visit** (`vac-6w` … `vac-9y`, `hpv-1` / `hpv-2`, `rsv-infant`) and adults (`td` every
  10 years from 18, `flu` / `covid` `seasonal` from 60 (from 18 `optionalFrom`: status `optional`, recordable; whose newest earlier record is done and within `REGULAR_SEASONS` (2) is upcoming / due and notified as usual, a skipped season ends it; `ItemState.optional`), `pneumo`, `shingles-1` / `-2` (`after`: ages
  from the first dose), `rsv` from 75); children's items until 18; `addAge` (a month end that doesn't
  exist: the month's last day). `status.ts` `personHealth` / `itemState`: done / skipped (recorded;
  a repeating one from its newest record, a dateless one from the day it was recorded; seasonal per
  `seasonOf`: 1 Oct – 31 Mar, a shot from 1 Aug counts), due, upcoming, **past** (a child's window
  closed without a record: "not recorded", never overdue), unknown (a repeating one never recorded,
  a second dose whose first has no date); `next` (the due one closing first, else the next to
  open). `health_records` (`lib/db/schema/health.ts`, migration `0039`): member = account or person
  (as chores' assignee, cascades), `code`, `day` (null: date unknown), done | skipped, note; a code
  recorded once replaces its record (`recordedOnce`), a repeating one adds one per day; accepting a
  person's invite moves theirs, removing a member deletes theirs (and their `health_notified`).
  **Vaccinations added by hand** (not in the schedule: travel vaccines, FSME …): code
  `"other:<name>"` (`schedule.ts` `CUSTOM_PREFIX`, `cleanCustomName`: one line, ≤ 60, `codeKey`: the
  name folded), no migration; input `{code: "other", name}` or `"other:<name>"`; every dose a record
  (the same name, case ignored, on the same day replaces it); `status.ts` `customItems`: one item per
  name after the schedule's (`custom: true`, title the newest record's spelling, done / skipped),
  also without a birthday; `health_records.next_day` (migration `0055_health_next`, API `next`, only
  for these, after `day`): the newest record's is the item's `from`, due (counted, `next`, notified
  as an opening window: `notify.ts` also takes members without a birthday who have one) from that
  day, never without one; the scan maps what fits no code to
  `"other"` with a name. `routes.ts` `handleHealth(env)`: `GET /health?today=&lang=` (`{members, canEdit, scan, asOf}`;
  editors everyone, **a viewer only themselves**, 404 for others), `POST /health/records {memberId,
  records}` (optional `id`: undo), `PATCH|DELETE /health/records/{id}`, `POST /health/past
  {memberId}` (every past one done, date unknown), `POST /health/scan {memberId, pages}` (`scan.ts`:
  ≤ 8 base64 JPEG / PNG pages to the family's AI with the name, birthday and codes, one completion;
  `parseScanAnswer` keeps codes of the member's age, no future dates or dates before the birth,
  `known` when recorded; nothing saved; `ai: false` without the AI); changes answer the member's new
  state. `notify.ts` `healthNotifications` (worker, from `notifications.notifyHour`): a window that opened in the
  last 14 days and a check-up's closing in ≤ 28 days (windows > 42 days), once each
  (`health_notified`), pushed to app devices only (`channelIds: []`): `recipientsFor`, a member with an account from `ADULT_AGE` (18) gets their own and nobody else, everyone else's go to the editors (plus a child's own account); the member's own push says "Your vaccination / check-up: …" (`ownVaccination` / `ownCheckup`), the others' "… for <name>", link
  `/f/{id}/health/{memberId}`. Assistant `tools/health.ts`: `get_health`, `record_health`,
  `remove_health_record` (undo: DELETE / POST back with the id), system prompt section, page
  `health`. The mock AI answers the scan prompt. App: `Features/Health/` (`HealthView`: due now
  across the family (swipe *Done Today*), the members → `HealthMemberView`: due, check-ups,
  vaccinations, *All Done* for the past ones, *Scan Booklet* (`paperScanner` → `HealthScanSheet`,
  suggestions ticked), `HealthRecordSheet` (date or unknown, done / skipped, note; a repeating one's
  earlier records), *Add Vaccination* (toolbar and the Vaccinations section's last row, editors /
  oneself: `HealthVaccinationSheet`: name with the member's own and common ones suggested, date,
  note, `HealthNextDoseSection` (the next dose: a day or an interval) → `HealthItem.customCode`;
  another dose and *Done Today* take the next after the same interval, `HealthItem.nextDose`); `HealthStore` (shared by the page and the sheets, `didChange(.health)`);
  *Find an Appointment* (`HealthBooking`: asks the assistant to start a search, else a new search);
  `AppRoute.healthMember`, `Module.health` (no ⌘-number), demo `demo-health.json` (dates
  `{{day:N}}`).
- **Connections between modules (phase 7):**
  - *Appointments → Calendar:* `cal_events` (`lib/db/schema/connections.ts`): events from
    `day` to `end_day` (wall-clock `start` on the first / `end` on the last "HH:MM", or null =
    all day), title, location, person, note, url, `source` manual | appointment with
    `source_id` = search, `source_item` = result (the slot's data is copied, results are
    pruned) | apple: imported by the app's Apple Calendar sync, `source_item` = the Apple
    event's key, `externalId` in the API, POST /events with an `externalId` the family has
    answers that event with 200. Repeating: `rrule` (an RFC 5545 RRULE value, `rrule.ts`: own
    parser / bounded expander over plain days, DTSTART always included), `exdates` (JSON), and
    override rows (`series_id` + `occurrence`, the original day) for occurrences changed on
    their own. `lib/calendar/events.ts`: occurrences (`PublicEvent`: `id` is always the
    series', `occurrence` its original day; `GET /events?from=&to=` (a range is required, max 3
    years), lists by day put a multi-day occurrence under each day), the stored form
    (`EventSeries`: `GET /events?raw=1`, `GET /events/{id}`), writes `POST`, `PATCH` /
    `DELETE /events/{id}[?occurrence=&span=this|future]` (none: the whole series; a date shift
    moves exdates and overrides along; `future` splits off a new series). `lib/appointments/booking.ts`
    (`bookSlot` once per slot, optional stop = search disabled; `removeBooking`; app routes in
    `lib/appointments/app-routes.ts`). GET `/families/{id}` adds `events` by day
    (`familyState`). The assistant's tools reach every module (meals, appointments, events
    with `endDate`, `rrule`, `occurrence` / `span`; see Assistant).
  - *Calendar → Meals:* `cal_entry_types.away` (optional `away` in the type API, export and
    import; `TypeRow.away?`). `lib/meals/meal-plan/away.ts` `awayDays`; `populateIteration`
    passes them as `assignSchedule({ skipDates })` and counts cooking sessions from the days
    at home; the plan page shows "Away · Type".
  - *Notifications:* `notification_prefs` (family + event: enabled, `channel_ids` JSON or
    null = all, `state` JSON memory). `lib/notifications/prefs.ts` (`getPrefs`, `setPref`,
    `notifyEvent`; events and defaults in `prefs-shared.ts`; `weekly_digest`: see Week ahead), `daily.ts` (`checkCoverage`
    from `notifications.notifyHour`: once a day, only when a gap day wasn't told before; server-local
    days). `notifyRun` skips when `appointment_found`
    is off.
  - *Overview:* `lib/families/dashboard.ts` (`familyDashboard`, `GET /overview`; no searches
    with appointments off). App: `Features/Overview/OverviewView.swift`; the chores card reads the
    device's `ChoresStore` (today's open ones and the overdue, ticked off there), not the dashboard;
    any card can be hidden on the device (`OverviewCardKind`, `@AppStorage("overviewHiddenCards")`:
    a card's context menu, the toolbar's Cards menu).
  - *Week ahead (phase 11):* `lib/digest/`. `checks.ts` `checkSchedule` (pure, thresholds as
    constants): per person over the next 14 days `overlap`, `tight_transfer`, `during_trip`,
    `packed_day`, `long_travel_day`, `travel_week`, `short_night`, `away_clash`,
    `drivers_needed` (children by birthday), `birthday_away`, `unassigned_overlap`; who an event
    is for comes from its `person` text (`attribution.ts` against `familyNames`), travel is an
    estimate (`travel.ts`) over event locations the worker geocodes with Photon into `geo_places`
    (`geo.ts`, at most 25 per family and day, `notifications.digestGeocode` false: off; requests read the cache
    only). `digest.ts`: `buildDigest` (`GET /digest?today=`, `routes.ts`; editors hide an issue
    with `POST /digest/dismiss {key}`, `DELETE /digest/dismiss/{key}`, `digest_dismissals`),
    the overview's `weekAhead`, the assistant's `check_schedule` (`tools/schedule.ts`) and the
    `weekly_digest` notification (`weeklyDigests` in the worker on `notifications.digestWeekday` from
    `digestHour`: channels get everything, each account's app only its own issues, the
    children's and unassigned ones). App: `Features/Overview/WeekAhead*.swift` (route
    `.weekAhead`, `/f/{id}/digest`; the sentence per kind is the app's, `WeekAheadText`).
  - *Search:* `lib/families/search.ts` (`searchFamily`, `GET /search?q=&today=&limit=`): recipes,
    events, notes, transactions, appointment searches, people (members + `family_people`) and the
    caller's own chats whose text holds every word (`normalizeForSearch`: case and accents
    ignored), grouped by kind, per kind title matches first then nearest to `today`, `limit` per
    kind (`more` counts the rest); turned-off modules are left out. The app's search tab.
- **Meals (`lib/meals/`, ported from cookless):** recipes, meal plan, cook view, tags. Tables in `lib/db/schema/meals.ts` (re-exported by `schema.ts`): `ingredients`
  and `units` are shared seed data (`lib/meals/seed.ts`, run by `scripts/seed.ts` at every
  server boot and by `npm run db:migrate`; test DBs aren't seeded, tests insert their own),
  the ingredients an internal list
  nobody edits (it makes the same ingredient of several recipes add up on the shopping list; the app never
  shows it): `recipes/ingredients.ts` `findOrCreateIngredient` finds a typed name in either language,
  `mergeDuplicateIngredients` (`scripts/seed.ts`, every boot) makes doubles one, moving the recipes' rows first;
  everything else belongs to a family (`meal_plans` → `plan_iterations` → entries).
  **No stored shopping list** (phase 10: it lives in the user's Apple Reminders):
  `shopping/needs.ts` (`shoppingNeeds`) computes live what the plan needs per shopping day
  (`computeShoppingSegments` + `aggregateShoppingItems`, leftovers left out), `GET
  /meals/shopping?from=&lang=` → `{days: [{date, items: [{key, ingredientId, name, category,
  quantity, unit}]}]}`; iterations carry `shoppingDates`.
  Pure logic in `lib/meals/domain/` (selection, schedule, aggregation, units,
  scaling), DB work in `recipes/`, `meal-plan/`, `shopping/`, reads in `queries/`; every
  function takes `familyId` and only touches that family's rows (404 otherwise).
  `createFamily` seeds the default `meal_tags`. App routes in `lib/meals/app-routes.ts` and
  `app-routes-plan.ts` (changes need an editor). REST in `http/api.ts`:
  `/api/v1/families/{id}/{recipes,recipes/{id}}` (API token, `lib/meals/route-auth.ts`). Photos: `sharp` → WebP under `MEDIA_ROOT` (`recipes/<id>_<ts>.webp`),
  served by `/api/images/…` to members of the recipe's family only
  (`lib/meals/images/serve.ts`); every photo there also as `?size=200|800` (longest side; `images/variants.ts`:
  made at the first request, kept under `MEDIA_ROOT/variants/`, never backed up, deleted with the photo
  (`deleteImageFile` / `deleteVariants`: a new way to delete a photo must use them), swept hourly by `cleanup`). **AI** (`lib/meals/ai/`, from cookless's `lib/ai`): `prompt.ts`
  (ported), `recipes.ts` (prompt context, tag/unit ids, `generateRecipeImage`), `generate.ts`
  (one chat completion through `lib/assistant/provider.ts` with the family's model —
  `familyModel()` in `lib/assistant/routes.ts` —; photos via `POST {base}/images/generations`
  with `ai_settings.image_model` (`lib/assistant/images.ts`, `familyImageModel`: generic, for any
  module that wants a picture), at an endpoint of its own when the family set one
  (`image_base_url` / `image_key_enc`, migration `0058`; API `imageBaseUrl`, `imageKey`; "" = the assistant's; works
  without the assistant's model; each stored key only ever goes to its own endpoint), or Gemini's native `generateContent` for a Gemini image model
  on Gemini's endpoint, or OpenRouter's images API with a shape instead of a size), `verify.ts` (zod check of the answer), `import.ts` (one recipe from a
  web page, `POST …/meals/recipes/import`: the browser's text or the page fetched with `net`
  (never private), JSON-LD / og:image read before `htmlToText`, `buildImportPrompt`, saved
  TO_TRY with "Source: <url>" in the description, the photo best effort; nothing is saved once the
  request's signal aborted, i.e. the client went away; with `background: true`, the share
  extension's, it answers 202 at once: `import-queue.ts` saves a `recipe_imports` row (input
  JSON, the starter's language, lease), the worker's `ImportRunner` runs `importRecipe` (claim by
  CAS + run token, at most `advanced.importMaxConcurrent`, a lost lease runs once more, then failed),
  deletes the row when done and pushes to the starter's devices; failed ones stay for
  `GET /meals/recipes/imports`, `…/imports/{id}/retry`, DELETE, cleanup after 7 days;
  `POST …/import/preview` reads the page without the AI: Recipe JSON-LD or not), `stream.ts` (the NDJSON stream
  of `POST /api/v1/families/{id}/recipes/generate`, inline in the server process: one
  user-started call with timeouts, cancelled with the request), `status.ts` (`mealsAi`: show
  the buttons; off with the assistant). Saving: `recipes/bulk-create.ts`; photo: the meals
  app route `…/generate`.
- **i18n:** `lib/i18n/locales/{en,de}.json` hold only what the server renders: the sign-in
  pages (`getI18n()`, `pages.*`, `auth.*`, `invite.*`, `onboarding.*`) and the notifications
  (`lib/notifications/locale.ts`). Tests check that both files have the same keys and that
  every literal `t("…")` key in `http/` and `lib/` exists. The app has its own strings.
- **Server settings (`lib/settings/`):** what administrators change in the app (Settings → Administration,
  *Verwaltung*) instead of the environment, which keeps only the secrets and what the server needs before it
  opens its database (`AUTH_SECRET`, `ENCRYPTION_KEY`, `APP_URL`, `WEBAUTHN_RP_ID` / `_ORIGIN`, `PORT`, `HOST`,
  `DATABASE_FILE`, `MEDIA_ROOT`, `BACKUP_DIR`, `NODE_ENV`, the container's `TZ`). `schema.ts`: every setting
  as a leaf (key "backup.keep", zod schema that also cleans, default = the old env default, the env variable it
  was, `secret`), `ServerSettings` (secrets open, in memory only) / `PublicSettings` (`hasSecretAccessKey`,
  `hasEncryptionKey`, `encryptionKeyId`). Table `server_settings` (migration `0047`): key → JSON, `updated_at`
  (only grows), `updated_by_id`; secrets sealed with `getSecretBox()`; rows never deleted. `store.ts`:
  `getSettings(db)` (cached per db, a look at count + newest `updated_at` at most every `SETTINGS_CHECK_MS`
  2 s), `saveSettings` (deep partial, `checkPatch`: 400 `SettingsError` naming each field, the storage only
  whole, an encryption key changed only with `confirmEncryptionKeyChange` (409)), `publicSettings`.
  `current.ts` `serverSettings()`: what code without a db reads (`moduleEnabled`, the relay, concurrencies,
  hours, `getRpName`); the server loads them before each request (`http/app.ts`), the worker with each
  turn; `manageTimeZone()` (both processes) sets `process.env.TZ` from `timeZone` (default: the container's).
  `env.ts` `takeOverEnvironment` (both at start): an env value of a moved setting without a row and not the
  default is written once (`ON CONFLICT DO NOTHING`) and logged, afterwards ignored: a warning at each
  start while its value isn't the one in effect, else a note (`differing` / `ignored`). Runners
  read their concurrency at each tick (a getter; tests pass `maxConcurrent`). Admin routes
  `lib/admin/settings-routes.ts`: `GET|PATCH /admin/settings` (`{settings, defaults}` / `{settings}`, 400
  `{error, fields}`), `POST /admin/settings/backup/test` (`{ok, problem}`), `GET /admin/backup`. Tests:
  `resetSettings()` (store) after each, `overrideSettings(patch)` (current) for a test's values,
  `setSettings(db, patch)` to save, `settingsWith(patch)` for pure functions.
- **Server info and modules (`lib/server-info.ts`):** `GET /api/v1/server` (public) →
  `{ name, version (OHANA_VERSION, else package.json), apiVersion: API_VERSION, modules, push, holidays, files }`.
  The app requires its `requiredAPIVersion` (apple `Core/Models/ServerInfo.swift`); raise
  `API_VERSION` only for a change an older app can't handle — otherwise the API only grows.
  The settings' `modules.disabled` (finance, meals, appointments, chores, assistant, knowledge, health; never calendar):
  `moduleEnabled()` (`lib/modules.ts` has the lists); `moduleOfFamilyPath` maps family API paths (finance, meals / recipes,
  appointments, chores, ai / agent, knowledge, health) for `handleDisabledModules`; the worker, the dashboard's searches, `mealsAi` and the assistant's tools check it.
- **Native app (`apple/`):** SwiftUI, one source tree `apple/Ohana/` for two XcodeGen targets
  (`Ohana` iOS 26, `Ohana-macOS` macOS 26; `project.yml`, the `.xcodeproj` is generated and not
  committed: `cd apple && xcodegen generate`). Pairing: the app opens `/device/pair?state=…&deviceName=…`
  (`http/pages/routes.tsx`, `lib/auth/device-pairing.ts`) in `ASWebAuthenticationSession`;
  signed out, the page sends the user to `/login?next=…` (`safeNext`: paths of this site only);
  "Connect" creates an API token named "<device> (app)" and redirects to
  `ohana://auth-callback?token=…&state=…`. `DELETE /api/v1/me` deletes the calling API token
  (the app's sign out). The app uses the family API and the other `/api/v1` routes with the
  Bearer token; each module has app routes in
  `lib/<module>/app-routes.ts` (`handle<Module>App`, plus `lib/meals/app-routes-plan.ts`),
  registered in the family API's route list before the module's own routes (which answer 404
  for other paths under their prefix); `POST /api/v1/families` creates a family; the account
  (`/api/v1/me/...`, `lib/auth/app-routes.ts`), the administration (`/api/v1/admin/...`,
  `lib/admin/app-routes.ts`) and invites (`/api/v1/invites/{code}`, `lib/families/invite-routes.ts`)
  share `lib/api/app-router.ts`. Without a server the app shows a read-only demo family:
  `Core/Demo/DemoServer.swift` behind `APIClient(demo:)` answers GETs from the templates
  `Resources/Demo/demo-<path>.json` (`{{day:N}}` etc., handlers in `Demo+<Module>.swift`), the
  account is a viewer, changes get 403; `AppModel.switching` puts `LoadingScreen` over the app
  while it moves between the demo and a server (`ConnectServerView` pairs, `DemoBanner` above
  every module). `/setup`, onboarding and login keep a `next` (`homeFor(user, next)`)
  so first-run pairing ends back on the pairing page. What needs the server's own site
  (adding a passkey, an email change confirmed with a passkey) opens `/account?state=…` the
  same way (`Core/Auth/ServerAccountPage.swift`, callback `ohana://account-callback`). The app
  checks `GET /api/v1/server` when connecting and on refresh (`AppModel.serverInfo`,
  `Phase.outdated`) and hides turned-off modules. In the app:
  `App/AppModel.swift` (server, token in the Keychain, `/api/v1/me`, selected family,
  `FamilyContext`: `FamilyAPI` + `didChange`/`revision` signals between modules, one observable counter
  per area, so a change redraws only that area's views),
  `Core/API/APIClient.swift` (errors `{error}` / `{message}` → `APIError`, 401 signs out),
  `Core/API/ResponseCache.swift` (offline: the last answer of each screen's GET kept under
  Caches per server, `api.cached("/meals/plan")` → `CachedGet` `saved()` / `fetch()`; the
  answers decoded last also in memory for the launch, `remember` / `recall`, ≤ 48, dropped when a
  newer copy is written, so a page built again shows its copy without reading the file; an answer
  whose body is the kept one's (`digest`) isn't decoded again but is that very value;
  `LoadState.run($state, api.cached(…))` shows the copy at once as `.saved(…, updating:)`,
  silently (no sync or save indicators anywhere: only errors show, in the error banner; with nothing
  to show yet `PageLoadingView`, empty for 0.4 s, then a spinner), and
  keeps it while the server can't be reached (`APIError.isUnreachable`: offline, no answer, a
  gateway's 502–504; any other failure goes to the banner, `showUnlessUnreachable`), loading
  again when the connection or the app is back (`reloadsWhenReconnected`); a page whose answer is about today
  loads with `.reloadsForNewDay` instead of `.task(id:)`, and views that mark today read `CurrentDay.shared.day`,
  not `Day.today` (`Core/Support/CurrentDay.swift`: midnight, the time zone, becoming active), or they stay on
  yesterday; `LoadStateView(keepsContent: true)` keeps the
  content the same view when the answer replaces the copy (else it's built twice; not for content with
  `@State` worked out from the first value, such as the cook view); editing waits for the server's
  answer; `AppModel` opens on the saved account and
  families; signing out or a new pairing clears it; `Core/Support/Connectivity.swift`;
  `Core/API/Prefetch.swift` loads the selected family's main screens and the meal plan's
  recipes in the background after launch / a family switch / reconnecting (every 15 min at most,
  not in Low Data Mode) through the screens' own request builders (`OverviewView.request`,
  `FinanceStore.listRequest`, …: keep them shared, or the screen won't find the copy; it keeps
  the raw answers, `CachedGet.refresh()`, without decoding them). **Off the main thread:** the
  app's code is on the main actor by default, so a model the screens load is declared
  `nonisolated struct` (and so is every type it holds, `Sendable`) conforming to
  `OffMainDecodable` (`Core/API/OffMainJSON.swift`): `get` / `send`, `CachedGet.fetch()` and
  `LoadState.run` then decode it off the main thread by themselves, and stores read their copy
  with `await get.savedOffMain()` (re-checking after the await that it's still the one wanted),
  not `saved()`; members that need the main actor go into a `@MainActor extension`. Polling
  stores skip an answer whose bytes are the ones shown (`CalendarStore.load`). Photos:
  `RemoteImage` asks for the smallest of the server's sizes that fits `maxPixelSize` (`?size=200|800`, always
  give it one for a thumbnail; filling, it takes the room it's given and never more, so frame it), decodes off the main thread and keeps the files under the
  server's `ResponseCache` folder (`RemoteImageStore`). Offline
  writes, server wins (a refusal drops the change and reloads): the calendar's queue of entry /
  note ops is kept on disk (`CalendarStore.queueFile`, shown on top of what's loaded)),
  `Shell/` (sidebar-adaptable `TabView` on iPad and Mac; on iPhone no tabs (`Module.onPhone`): a
  `NavigationSplitView` collapsed into one stack (`FamilySidebar.swift` `PhoneShell`, as Mail's
  mailboxes): the family page is its root, the page on screen pushed over it, opening on the last one
  (`@AppStorage("phoneModule")`, so also after the app was closed; `preferredCompactColumn` bound to
  `AppModel.showsFamilySidebar`); the system's back button ("Ohana") and swipe go to the family page,
  a row or a swipe to the left there back to a page. What's pushed stays on that one stack
  when the page under it changes, so a route (or another page) opened over a pushed page starts a new
  stack (`PhonePageStack`, `FamilyContext.open`), whose page takes it; a route to another page also closes
  the assistant's sheet, which keeps its unsent message (`AssistantChatStore.keepDraft`). Settings → This device → *Start page*
  (`Shell/StartPage.swift`, `@AppStorage("startPage")`, "" = the last one, the default) picks a page
  the device opens on instead: at launch (on iPad / Mac each new window) and when the app comes back
  after 15 min in the background, unless a notification or link opened it (`AppShell.returned(to:)`).
  The column follows `showsFamilySidebar` an update after the page changed (`PhoneShell.column`): both at
  once, the new page's `.task`s were cancelled and never ran again. What pushed pages read from the environment goes
  around the split view (`shellAssistant`), not on the page's own stack. The detail column holds only the page on
  screen (several pages' stacks in it merge their toolbars), but the same page stays the same view
  while the family page shows, so it's kept as it was left; what polls (the calendar, the knowledge
  base, the recipe imports) waits for `shellPageVisible` (false while the family page shows). A page
  built again finds its data at once: the calendar's and finance's stores are kept by the shell per
  family (`ShellPageStores`, `\.pageStores`), the `LoadState` pages read the cache's memory; on iPad
  and the Mac the launch picks tabs behind the loading screen for at most 600 ms (`launchLoading`,
  `prebuildPages`, `prebuildBudget`: none is begun that would go past it if it took as long as the slowest so far; the rest are built when opened; on iPhone the screen goes once the first page shows its content, no `PageLoadingView` on screen, after 400 ms at most, `firstPageShown`; not the search or the assistant: they take the keyboard), the Mac's toolbar
  hidden meanwhile); settings pinned at the iPad sidebar's foot (`tabViewSidebarBottomBar`); on the Mac the assistant has a sidebar section of its own ("Tools") and *Scan letter* (`Module.scanLetter`, `isAction`: a tab only for its row, picking it opens the scanner; so not in the family menu there) and the foot *Settings* (`MacSidebarFooter`; `BarDividerHider` takes away the line SwiftUI draws above the bottom bar, `SidebarWidthKeeper` gives the sidebar a 200 pt minimum: the tab view's had none and cut its rows off), which are no tab but a window of their own (`Features/Settings/SettingsWindow.swift`, the `Settings` scene, ⌘,; its window is set to the unified toolbar, `UnifiedToolbarWindow`: the scene's own style puts the title on a row above the items): a sidebar like the system's Settings (account, the selected family's pages, the modules', this device's, administration) and the page beside it, following the main window's family; `AppShell.show(.settings)` opens it (`Module.isWindow`) and the window takes the settings route (`takeRoute(for: .settings)`; the memory and the data pushed on their parent page); family switcher: on iPad and Mac
  a system `Menu` (`FamilyMenu`) at the top of the sidebar, where the tab view has no sidebar (a
  narrow iPad window) the same menu from each page's toolbar with the settings in it
  (`FamilyPickerButton(showsSettings:)`, `ShellToolbar`), on iPhone the family page (the family on
  screen as the title's subtitle, every page but the assistant with the one on screen highlighted
  (Search's ready to type), scanning a letter, the settings; the families to switch to with one
  *Add Family* menu (new / join) are in the settings there, `FamilyListSection`), the assistant ⌘J: a round button at
  the bottom right of every page (`Features/Assistant/AssistantFloating.swift`,
  `AssistantFloatingButton`: the assistant's color, a still dot while a turn runs, an ✕ while open;
  not on the assistant's own page; on iPad and the Mac an overlay of each tab's page,
  `.assistantFloatingButton`, hidden on iOS while the keyboard is up; on iPhone floating on each page,
  given by `shellPageItems()`, which module roots get from `shellToolbar()` and a page pushed onto a
  module's stack adds itself; never in a bottom toolbar, whose scroll edge effect dims a tall band of
  the page, so iPhone pages have no `pageSearchable` field (the search page finds things); a bar or
  banner at the page's bottom (the calendar's bar, the undo banners, Finance's toast) lifts it above
  itself with `.liftsAssistantButton()`) opening a panel floating over the page above it on iPad and the Mac
  (`AssistantFloatingPanel`, an overlay of the shell, 400 pt, below the page's toolbar: it never
  resizes the page, opening only scales and fades it) and a `.sheet` on iPhone and a narrow iPad (`AssistantSheet`: it
  slides up empty at once and the chat fades in on the way; built with it, the chat held up the slide)
  (`Module.notPages`; both presentations always attached, so a size class change doesn't rebuild the
  shell); the button counts as a viewer of the chat (`addViewer`), so a turn is followed
  to its end after the panel closes; and its own
  page, `AppRoute`: `family.open(.recipe(id:))` etc. switches to the module, whose root takes it
  with `family.takeRoute(for:)`; server paths `/f/{id}/…` and `ohana://f/{id}/…` map onto routes;
  the search tab (`Module.search`, `Tab(role: .search)`; on iPhone a page like the others, ⌘K → `family.startSearch()`,
  `Features/Search/`) opens its hits the same way, a transaction as `.financeTransaction`; on the
  Mac it's no sidebar row but a field at the right end of every page's toolbar, `ShellSearchField`
  (added by `.shellPageItems()`, `family.searchQuery`; typing shows the search page,
  whose field then takes the keyboard, `searchHandoff`): every toolbar ends the page's items, then
  search; a page's own filter is `.pageSearchable` (on the Mac a field among its items: the
  system's `.searchable` field always goes last)),
  `DesignSystem/` (animations: only the shared timings and transitions of `Motion.swift` (`Motion.change`, `.step`,
  `.quick`, `.scroll`, `.banner`, `.fade`; `.banner(edge:)`, `.step(forward:)`), which heed Reduce Motion, never a
  literal `.snappy` or a bare `withAnimation {`; an `.animation(_:value:)` inside an `if` or on a `Group` around it
  never animates that coming or going: a `ZStack` around the `if`, the animation on that, and a banner's on the
  banner, not the page; `LoadStateView` fades content in for its spinner, `$state.animatingReloads()` moves changed
  rows on a reload, `RemoteImage` shows another size of the photo from memory meanwhile and fades in what it loads;
  solid content cards — Liquid Glass only on bars and floating controls —, `.readableWidth()` on every page's list or grouped form (a 760 pt column on wide windows; scroll pages cap their stack with `.frame(maxWidth:)` instead), error banner, `CancelButton`/`discardGuard`; asking before an action is a centered `.alert` with its own Cancel button, never `.confirmationDialog` (iOS 26 draws that as a popover pointing at its button); the module sets `newItem`/`moduleMenu` focused values for File ▸ New and its menu; the Mac draws those menus in the menu bar, where views have no `AppModel` / `FamilyContext` in their environment: pass values in, never `@Environment` them there), `Features/<Module>/` (plus `Account/`, `Admin/`).
  On iPhone a page's toolbar stays small (the main action, perhaps a filter, one More menu in
  sections; the assistant is the round button at the bottom): what doesn't fit iOS moves into an overflow menu of its own, with the page's
  More as a submenu, so a full page leaves something out instead (no page's own search field
  there); segmented pickers go under the navigation bar there (`safeAreaBar`, as in
  Meals and Finance), not in it (they can't shrink).
  On the Mac nothing goes in the toolbar's centre (`.principal`): a page's picker or switcher goes
  beside the title (`.navigation`, as in Finance, Meals and the Calendar), since a centred one leaves
  only half the width for the page's buttons and the search fields, and the buttons that don't fit
  (More among them) don't show in a narrower window.
  Drag and drop (iPad, Mac) carries the payloads of `Core/Support/DragItems.swift` (own UTTypes,
  declared in `project.yml`, each naming its family): a recipe or a planned meal onto a day of the
  meal plan (`MealPlanDrop`; the plan's recipe column, `MealPlanRecipeColumn.swift`, its recipes loaded by
  `MealPlanView` and kept on the device as one copy, `MealPlanRecipes`), a calendar
  event onto another day (`CalendarEventDrag.swift`, `CalendarStore.moveEvent`; the grids' selection
  gestures step aside on an event label).
  Chores (`Features/Chores/`): `ChoresView` shows one day (a day bar under the navigation bar:
  back / forward, date picker, Today) in Morning / Day / Evening sections, Overdue on top on today,
  from `GET /chores` + `GET /chores/agenda` (62-day windows from today − 30, `ChoreAgenda.window`;
  an item ticked off here stays 0.7 s where only open ones show, `ChoresStore.justDone`, so the tick is seen;
  closed (left, or the app away) for 15 min, it comes back on today: `ChoresView.backToToday`); rows tick an occurrence off (`POST …/done`, `day` for repeating ones) and show a bell while the
  caller is subscribed (`…/subscribe`: context menu, leading swipe, editor). Local-first, without sync indicators: `ChoresStore` (one per
  family, `FamilyContext.chores`, shared by the pages and the editor) shows the `ResponseCache`
  copies at once and refreshes silently (appear, active, reconnect, `didChange(.chores)`); changes
  (`ChoreChange`: create with a client-made `id` (a 409 counts as done), update, delete, done,
  subscribe) apply at once (`ChoresSnapshot.apply`; a changed chore's days via
  `RepeatRule.occurrences`, `RepeatRule+Occurrences.swift`, the server's expander ported; days
  outside the loaded windows are worked out from the chores) and wait in a queue in Application
  Support `Ohana/Chores/` (`queueFile`, removed on sign out / pairing) sent in order (after each
  change, at launch / active via `AppModel.sendQueuedChanges`, reconnect); a 4xx drops the change
  and reloads, a network failure retries with backoff. `ChoresAllView` lists every chore by part;
  `ChoreEditor` (saves and closes at once; one *When* picker: a part of day or At a Time,
  `ChoreWhen`, repeat via `RepeatEditing`, Notify: the family's accounts, the signed-in
  user ticked on a new chore; viewers get only "Notify me"; a time's part and a part's usual time
  by the family's `ChoreDayParts`, `ChoresStore.dayParts`). Kept lean: no explanatory footers.
  Settings → Chores (`ChoreSettingsView`, `.settings(.chores)`, also the chores page's More):
  when each part of the day starts, editors change them (PATCH once the pickers rest).
  A chore notification's `/f/{id}/chores/{choreId}?day=` opens that day and highlights it
  (`AppRoute.chore(id:day:)`).
  The shopping list is a Reminders list (`Core/Reminders/`: `RemindersStore` wraps one
  `EKEventStore`; `ShoppingReminders` per server + family on this device, in `UserDefaults`: the
  chosen list and the keys already written). `sync` writes `GET /meals/shopping?from=today` one-way
  into it (`ShoppingReminderPlan`, pure: one reminder per item, due on its shopping day, url
  `ohana://f/{id}/meals/shopping/{date}/{key}?q=&t=` as the marker; quantity changes update a
  reminder only while its title is still Ohana's, items gone from the plan are removed likewise,
  deleted ones don't come back); `ShoppingRemindersUpdates` in `AppShell` syncs on becoming
  active, a family switch and meals changes; set up in `Features/Meals/Reminders/` (Settings →
  Shopping List, the meal plan's More menu). Off in the demo. The assistant's Reminders card
  (`edit_reminders`) applies its ops through `RemindersStore` too. Its Calendar card
  (`edit_apple_calendar`, `Features/Assistant/AssistantAppleCalendar.swift`) applies through
  `Core/Calendar/DeviceCalendarStore.swift` (EventKit behind a protocol; read-only access check,
  the assistant never asks for it); every chat request carries `appleCalendar` next to `reminders`, each
  only while the person shares it (`AIConsent.Sharing`, off at first, whatever the system allows).
  **Consent to the AI** (`Features/Assistant/AIConsent.swift`, `AIConsentSheet.swift`): each person's, on the
  device, per server, account, family and provider. Personal data goes to the AI only through
  `FamilyAPI.aiRequest` / `sendToAI`, which take an `AIAgreement` only `AIConsent` hands out: a new feature
  that sends any needs one. What runs by itself never asks (sorting after an import: `similarOnly`). Not
  for recipes, nor in the demo. An editor's consent for the documents: `KnowledgeConsentSection`.
  Its Notes card (`edit_knowledge_notes`, `Features/Assistant/AssistantNotes.swift`; only while the
  family's files aren't on the server) writes on Apply, without a second dialog, into the linked knowledge folder (`FamilyContext.assistantNotes`):
  coordinated atomic UTF-8 writes, a create never overwrites, an update only while the file's
  SHA-256 is `baseHash` (its Finder tags kept unless new ones are given), each written note queued
  with its text (`KnowledgeIndexer.enqueue`), tags-only changes by a forced folder read.
  Scanning (`Core/Scanning/`): `DocumentCamera` (VisionKit; elsewhere and on the Mac a photo /
  PDF picker whose pages `ScanPages` crops: Vision's document detection + `CIPerspectiveCorrection`),
  text with line boxes read on the device, and `ScanPDF` / `ScanFiling`: any scan (letters and
  receipts) can be saved as a searchable PDF (invisible text layer, Title / Keywords) into the
  folder chosen last (a bookmark in `UserDefaults`, security-scoped on the Mac: entitlement
  `files.bookmarks.app-scope`), with an editable name and tags (Finder / Files tags, the
  `_kMDItemUserTags` xattr). With the family's files on the server an editor's scan goes there
  (`ScanFolder.server`, no picker): kept on the device first with its text (`ScanOutbox`, Application
  Support `Ohana/Scans/`, outside what signing out removes), then sent. Else, with the family's knowledge folder linked on this device
  (`FamilyContext.scanKnowledge` → `ScanKnowledge`, passed into every `ScanFiling`: letters from
  every entry point and receipts) scans file into its root instead (`ScanFolder.knowledge`, no
  picker, the section shows "Knowledge › <folder>") and are queued with their text per page
  (`KnowledgeIndexer.enqueue`, no second OCR; a scan without text isn't; during a run it's listed
  in that run's manifest and sent after it, a run never swaps its text for a re-read; a folder
  changed while the sheet was open is told in the banner); the server's `GET
  /knowledge/tags` (cached, at most 3 s) joins the existing tags. Letters (`Features/Letters/`): *Scan letter* in the family menu, the
  `ScanLetterIntent` App Shortcut (Spotlight, `LetterScanInbox`) and the assistant's paperclip,
  all through `FamilyContext.scanLetter()` / `ShellLetterScan` → `LetterReviewSheet`; photos and PDFs
  shared to Ohana or opened with it (`CFBundleDocumentTypes`, rank Alternate, also text files; `AppModel.open` with a
  file URL → `LetterScanInbox.receive`, files arriving together go together, iOS's copies deleted
  once used, `SharedLetter.discard`) go, with the assistant at hand (not the demo), where an alert
  says: *Attach to Chat* (a new chat with them attached, `AssistantSharedFiles`: a PDF as its text,
  its own or read on the device; text files always go there) or *Review as Letter*, skipping the
  scanner to reach the same review as picked pages (`letterScanFlow(shared:)`) (name, date
  and tags suggested by `LetterSuggestions`: Apple's on-device model, else rules; tags only existing ones:
  saved with a scan on this device, or on the files in the folder, `FolderTags`, as neither Finder nor
  Files has an API for its tag list; never one hidden with a tag chip's *Don't Suggest*
  (`ScanFilingSettings.hiddenTags`, this device; saving a scan with it typed in brings it back); a family member named in the letter brings the tag of their name or its
  short form, `NameMatch`: "Michi" for Michael; whose letter it is (`person`, not necessarily who scans it) names the file
  "date_Person_Title" with that person's tag; the server's `filing` (from `POST …/ai/letter`, sent the
  existing tags) beats Apple's model, which beats the rules, field by field (`LetterReview.merged`); never over the user's edits).
  Into the family's files on the server (`ScanFolder.server`) any scan has people of its own instead of name tags: `ScanFiling.members` /
  `people` (the *People* chips), suggested from the letter's person and from the tags that stand for just one member
  (`LetterReview.suggestedPeople`, `NameMatch.members(namedBy:in:)`; those tags are neither suggested nor in *Recently used*); sent by
  name in `finderTags`, never remembered as tags, with `peopleEdited=1` once the members were there to pick from (the upload's people are
  exactly those named, also nobody: `people_edited`, so the card never guesses over the user's choice). Other folders keep the name tags. From the shell (assistant on, editor, not the demo) the sheet also sends only the
  text to `POST …/ai/letter` (`LetterFind.swift`) and lists the events, tasks and deadlines found at
  its bottom, ticked, each editable (`LetterItemEditor`); Done saves the PDF, then adds the ticked
  ones with `AssistantSuggestionsApply` (failed ones stay, Done retries them). The paperclip
  attaches the text to the chat instead. The assistant's `suggest_items` card (`AssistantSuggestions.swift`,
  `AssistantSuggestionsCard`) ticks each suggestion; Add creates the events (`POST /events`) and
  the reminders (`RemindersStore`), then answers `…/suggestions`.
  The assistant's memory (`Features/Assistant/AssistantMemory*.swift`): Settings → Assistant →
  Memory (`.settings(.assistantMemory)`) lists it by module, editors add / edit / delete
  (`didChange(.memories)`); the `edit_memories` card (`AssistantMemories.swift`) ticks each op,
  texts editable, Save applies them through `/ai/memories` (failed ones stay, Save retries only
  those) before answering, Not Now declines.
  The assistant: `family.ask(prompt, send:, newChat:, attachments:)` opens it ready to type from anywhere (⇧⌘J, the Mac's menu bar item (`MenuBarItem`, an AppKit status item: SwiftUI's `MenuBarExtra` re-sets its icon on every window redraw and crashed the app), the
  `AskOhanaIntent` App Shortcut). The chat (`AssistantChatView`, the same in the panel, the iPhone's
  sheet and the page) has one header everywhere: Chats (the history, pushed; not on the page with its
  list column), the title, New chat, More (Open as a page, Move to …, Copy, *Copy Prompt for AI Agent*: `POST /agent/token`'s prompt to the clipboard, not in the demo, `AssistantAgentPrompt.swift`; settings; it never reads
  `\.dismiss` itself, `AssistantDismissReader` keeps it: on the iPad's page that redrew the chat
  without end). It shows at
  once: the conversation doesn't wait for the settings (only the composer does), a chat being opened
  shows `AssistantChatSkeleton`, a long one draws only its last rows, about two screens by how much
  they hold (`AssistantItemWindow`: opening must cost the same however long the chat is, every drawn row is laid out),
  earlier ones added above once the user's scrolling rests near the first (`addEarlier`, `keep(distanceFromBottom:)`; "Show
  earlier messages"); new items animate in by count (never per streamed piece; opacity and a small
  offset, nothing scales), not those a chat opens with, and another chat cross-fades
  (`AssistantChatStore.session`). The chat stays still while an answer fits: the last turn (from the
  user's last message on) is at least the chat's visible height (`AssistantTurnLayout`,
  `AssistantChatTurns.swift`), so sending scrolls to the end, which puts the message at the top, and
  the answer grows into the room below; growing past the bottom, the chat follows it while the end
  was in view (scrolled up: "Jump to latest"), and a change of the visible height (keyboard, window)
  keeps the end in view (`AssistantScrollFollow`). Tool calls one
  after the other are one row (`AssistantItemGroups`, `AssistantToolGroupRow`: the running one with a
  spinner, then "Used 3 tools", a tap unfolds them); the activity line has one symbol, pulsing on iOS only (on the Mac a
  repeating symbol effect starved the main actor: the stream's end never landed), and no timer. Messages aren't selectable in place (iOS: costly to lay out; the Mac: SwiftUI's selectable text
  froze, then crashed the app at the first click, its field editor laying itself out without end, so
  no `.textSelection` in the chat or the source sheet there): their menu's *Select Text* opens the plain
  text in a sheet (`AssistantSelectTextSheet`, TextKit 1 `UITextView` / `NSTextView`: TextKit 2's stayed
  blank on iOS). Web and email addresses and phone numbers in answers are links
  (`AssistantMarkdownBlock.detectLinks`, not in code; Markdown links may be http(s), mailto, tel or `/f/…`). Paste in the
  composer attaches the clipboard's pictures, and long text (≥ 1 000 characters or 10 lines,
  `isLongPaste`) as "Pasted text.txt"; shorter text goes into the field. iOS: `AssistantTextPaste`
  (the field's UIKit text view's paste delegate; rich text only while the clipboard holds a picture
  and no text, so Paste is offered), pictures by `pasteDestination` from iOS 27; the Mac a ⌘V monitor. The paperclip's photo library and file picker are UIKit's in a `.sheet` on iOS
  (`AssistantPickers.swift`: SwiftUI's `.photosPicker` / `.fileImporter` never showed in the chat there). The composer
  never takes the keyboard while the pushed chats slide away (`openChats` lets go of it first, `chatsLeft` takes it):
  the sheet made no room for it and the composer stayed behind it; still hidden once the keyboard is up, it's asked for
  again (`AssistantComposerPlace`). It opens on a new chat
  (the welcome: only the sparkles and "How can I help?"; earlier chats are in Chats) unless the latest chat runs or was
  active in the last 15 minutes (`restoreLatest`, `reopenWithin`; a chat reopened that way gives way
  to a new one once quiet, `leaveQuietChat`, asked before the assistant opens (its button, `AppShell.openAssistant` for ⌘J and the rest), unless the user picked one); `preload()` (the shell, at start) decides on
  the list's device copy and loads only that chat. A chat's answers are parsed off the main thread
  before it's shown (`AssistantMarkdownCache.prewarm`: its last 40 visible items, in `open` and
  `fetch`). Few moving parts: the floating button shows a still dot while a turn runs (it reads only
  `store.turnRunning`), `store.turn` is assigned only when it changes, streamed text shows every 80 ms and `activity`
  is re-assigned while writing at most once a second (`lastTextAt` has the last piece). The knowledge base's documents are in Spotlight on iOS (`KnowledgeSpotlight.swift`: name, tags, summary, keywords;
  again when the files' anchor changed or after an hour; on the Mac the File Provider extension answers the system's search),
  recipes on both (`RecipeSpotlight.swift`: every family's,
  after loading the account and after recipe changes; emptied in the demo / with Meals off; a result
  opens `ohana://f/{id}/meals/recipes/{id}`). The recipe list's *Import from Web* sheet
  (`RecipeImportView`, editors, with the meals AI) posts a URL to `…/meals/recipes/import`, then
  offers to open the recipe or undo (DELETE it). The share extension instead first says whether the
  page is a recipe (`Preprocess.js` finds schema.org Recipe JSON-LD in Safari on iOS, else
  `…/import/preview`), asks, then hands the page off (`background: true`, 202) and closes; the
  worker imports it, and the recipe list shows the waiting / failed ones as placeholder cards on
  "Want to try" (`RecipeImports.swift`, polling `GET …/meals/recipes/imports`; a banner on
  Favourites). `SharedPage.combine`: a Safari result without its own URL (a crashed tab) doesn't
  count, the shared URL does. From outside the app: Siri / Shortcuts actions without opening it
  (`App/Intents/CaptureIntents.swift`: add to the shopping list (a reminder in the family's Reminders list), add an event, import a recipe;
  `IntentConnection`) and the *Save to Ohana* Safari share extension (`apple/ShareExtension/`,
  targets `OhanaShare` / `OhanaShare-macOS`, bundle id `de.fa-krug.Ohana.Share`; iOS sends the
  page's text via `Preprocess.js`). Code both use is in `apple/Shared/` (`Keychain`,
  `SharedConnection`): no App Group — the app mirrors the server URL and selected family into the
  shared Keychain access group next to the token, and removes them on sign out.
  **Readable colors** (`DesignSystem/Contrast.swift`, `Tints.swift`; `ContrastTests`): the accent `Color.ohana` has a
  value per appearance and Increase Contrast, as the asset; initials and symbols on a color are
  `BadgeInk` on `BadgeFill`, never white on `.gradient`; a status line colors only its symbol
  (`.labelStyle(.status(.orange))`), never its text. An icon-only button gets `iconHitTarget()`. The year grid's
  text is never under 11 pt (Mac: 10): `CalendarYearCellPlan` leaves out what has no room; with Differentiate
  Without Color it draws the types' symbols. The app icon is `Resources/AppIcon.icon` (Icon Composer).
  Member colors: `DesignSystem/MemberColor.swift` (the server's palette by key, `FamilyAvatar`
  (the member's photo when there is one, `RemoteImage` over the initials), `MemberIcon`: the small
  tinted avatar, `MemberPhoto`: path, the upload as an upright ≤ 2048 px JPEG; on `FamilyMemberPage`
  the big avatar is the control: a tap opens `MemberPhotoCropper` (gestures only: pinch anchored at
  the fingers, drag, rubber-band then settle, double-tap 2×; on the Mac also scroll / ⌘-scroll;
  VoiceOver adjustable; pure math in `MemberPhotoCropGeometry`) on the original, or the library
  first without a photo; choosing another picture or a file and removing are in the editor and the
  avatar's context menu); a member's name as text only where there is room (the
  type editor's member picker, Apple Calendar runs titled "Type (Member)"), elsewhere (type
  chips, settings rows, the overview) the icon only; grid cells are the plain color. The color is
  chosen on `FamilyMemberPage`; a type's member in `CalendarTypeEditor` (changing it or the order
  reloads the types: their shades shift). A type shows as `CalendarTypeBadge`
  (`Features/Calendar/CalendarSymbols.swift`): the member's initials, then its SF Symbol on its
  color (`CalendarRole.defaultIcon` until one is picked in the editor's `CalendarSymbolGrid`); a
  note's icon is an SF Symbol too (`CalendarSymbol.noteIcons`), tinted in the theme color (on a
  type-filled cell the cell's ink). The pickers' symbols, their names and the words (German and
  English, folded) that suggest them are `CalendarSymbol.catalog` (`CalendarSymbolCatalog.swift`);
  `suggestions(for:)` (an emoji in the text first, then keywords: ≥ 5 letters anywhere, shorter at
  a word's start) fills the grid's Suggested row, and a new comment / a renamed type showing its
  role's icon takes the best one until an icon is tapped. Tooltips on touch: `.longPressTip(_:)`
  (`DesignSystem/LongPressTip.swift`, a popover bubble after a long press, `.help` on the Mac;
  not inside a Button: the selection bar's type chips are tap-gesture views for that).
  Calendar events in the app: `CalendarEvent` is an occurrence (list identity `uid` = "id@occurrence"),
  `CalendarEventSeries` the stored form; `RepeatRule` (+`Text`: summaries, the editor's presets)
  parses / writes RRULEs; `CalendarEventEditor` / `CalendarEventRepeatViews` (Apple-like Repeat and End
  Repeat, "this event only / future events"), `CalendarEventRequests` (pure request builders; moving a
  whole series shifts its BYDAY), `CalendarEventText` (how a multi-day event reads on each day);
  `CalendarStore` snapshots the series (`GET /events/{id}`) before a change for undo.
  The wide calendar (iPad, Mac): from `CalendarLayoutRule.sideColumnFrom` the selected days' details
  are a column beside the grid, below it narrower (capped at `detailsMaxWidth`); zoom is in More,
  pinch, ⌘+/−/0 and the Calendar menu (the toolbar: year, Year / Month, Undo, More). The year grid can align weekdays (`CalendarWeekdayAlignment`, 37 columns: every
  consumer finds days through `CalendarGridLayout.Year`); under it `CalendarLegend` lists the year's
  types, a click highlights one (`CalendarStore.highlightedTypes`, other days `Info.dimmed`, Esc
  clears). Days before today are faded, nobody's gray types drawn darker in dark mode
  (`CalendarTypeColor`, `CalendarDayLook`).
  Apple Calendar sync (`Features/Calendar/AppleCalendarSync*.swift`, Settings → Calendar), per device
  and family through EventKit: `AppleSyncPlanner` (pure, tested) plans, `AppleCalendarSync` runs it
  (at launch, foreground, every 15 min, `EKEventStoreChanged`, `FamilyContext.didChange(.events/
  .calendar)`) and keeps the links in Application Support `Ohana/CalendarSync/`. Events both ways
  (Ohana wins a conflict; viewers one way), a repeating event as one series (`RepeatRule` ↔
  `EKRecurrenceRule`, master by `calendarItemIdentifier`) whose occurrences changed or deleted on
  their own sync day by day within the window (`AppleSyncException` per original day; one pass more
  after a series changed as a whole), day entries as all-day runs to Apple (types of one role share an event, those without a role only by name: `AppleSyncSpan.typeIDs`, title "Type (Member, Member), Type (Member)", split where the set changes; not of types with `appleSync` off; a run deleted there takes its days out of Ohana, of all its types, for editors, when Ohana still has it as recorded in `entryRuns` and no other device's copy or regrouping of it is left, held back like events when many go at once; other Apple-side changes are put back); Ohana's copies
  carry `ohana://f/{id}/calendar/{day}?event=|entry=` as their URL and imports keep their
  `externalId`, so devices sharing an iCloud calendar link instead of copying twice.
  **The family's files on the device (phase 14).** Two modes: `FamilyContext.files` (a `FilesAPI`,
  `Shared/FilesAPI.swift`) is there when the server says `files` and has the module on: files are the
  server's, Settings → Knowledge is `KnowledgeServerSettings`, no new folder can be linked; nil (older
  server, the demo): the linked folder only, as below. A folder linked before keeps being read by `KnowledgeIndexer`
  in the first mode too, until it's moved. `FamilyContext.knowledgeFiles` → `KnowledgeServerFiles`
  (`Core/Knowledge/Server/`, editors only, one per family, one piece of work at a time: move, inbox,
  reading; scans beside them; outages with backoff; asked by `indexKnowledge()`, the Mac's `InboxWatcher` and
  15-min timer, `runInBackground` on iOS).
  **Importing** (`Core/Knowledge/Inbox/`): `FileImporter.take` is the only code that puts an original in the
  Trash, through `ImportTrash.move` (`trashItem`, never `removeItem`), and only when all hold: hashed, the
  server answered an untrashed file with that very SHA-256 (found by `lookup`, else uploaded with `ifNew`),
  size and date still those hashed, asked within a file coordination, and the account / folder still
  current (`isCurrent`). Emptied subfolders go the same way (`ImportTrash.emptied`: only ones files were
  taken from and with nothing but .DS_Store). Don't add a second way out. `ImportPlan.swift` (pure): what is
  looked at (`ImportLook`, `FilesIgnore`), when a file is finished (`ImportSteadiness`: two looks 5 s apart), what
  couldn't be taken and why (`ImportLedger`, not tried again until the file changes or the inbox is chosen anew).
  Pages, Numbers and Keynote packages (`Core/Knowledge/IWork/`, listed only by an import: `KnowledgeWalker`'s
  `iWorkPackages`) go as their single file (`IWorkDocument.singleFile`: the package's files with `Index.zip`
  unpacked into one stored zip, the same bytes each time; `ZipArchive.swift`), made in a temporary folder:
  that file is hashed, sent and confirmed, the package's `print` (size of all, newest date) checked before the
  Trash. Their text is read on the device (`IWorkArchive`: the `.iwa` files' Snappy blocks and protobuf,
  `TSWP.StorageArchive` texts and Numbers' string tables; `KnowledgeText` reads both forms).
  `KnowledgeInbox` (a bookmark per server and family, `InboxFolder`; `InboxPlacement`: never in, around or the same as a
  knowledge folder, Ohana's places, another inbox, the home folder, iCloud Drive) reads each text before the
  original goes and gives it the family's tags that fit; `KnowledgeNewNote` offers a name on the document.
  `FolderMove` (started by `KnowledgeServerFiles.beginMove` at its next round, without asking, once the server
  keeps the files: not for a folder another device moves (marker `moving`) or moved; a job an older version
  stopped or left goes on; kept in `move.json`, goes on after a relaunch): first the marker
  gets `moving: true` and the folder is `isMoved`, as a manifest of an emptying folder would
  report the family's documents missing; other devices ask `FolderMoved.check` before every manifest. Then the
  importer with `source: .folder` (every file at any depth, flat, its folder names and Finder tags as tags; the server's documents
  keep text and card), `POST …/folder-moved`, and once nothing more can go (iCloud loaded everything) the folder
  is unlinked and becomes the inbox (`emptied` → `adoptInbox`, unless one is chosen): what stayed is the inbox's.
  `FilesReader` downloads and reads what `…/unread` lists (iOS: not on cellular), also *Read Again*; a file this
  device can't read gets its name, folders and tags as its one page (`KnowledgeNameText.use`, `scansChecked`), so it
  is found: for good (`.final`: `.failed`, or a format no device reads, `KnowledgeText.readsAnywhere`), or, for one a
  Mac reads (Word, OpenDocument on iOS) and a server that says `byName` on `…/unread`, marked `byName: true`
  (`kb_documents.by_name`, migration `0049`: such a text never replaces real text, real text always replaces it);
  `…/unread?reads=` (`readsBeyondOthers`, a Mac's `doc,docx,odt,rtf`) offers those files again to a device that reads
  them. Without the server's `byName` they're left to a Mac; the linked folder's indexer also leaves them; `FilesCache` keeps opened originals by hash (Caches `Ohana/Files/`, 500 MB, gone on sign out).
  UI: `KnowledgeFileActions` (*Edit*, trash, show in Finder; no moves: there are no folders; *Edit* opens `KnowledgeDocumentEditor`: name, people
  (several, in the order picked: `PATCH …/documents/{id}`), tags; a linked folder's document only its people; it sends only what
  changed, `KnowledgeDocumentChanges`; rows show `KnowledgePeopleLabel`), Settings → Knowledge → Tags
  (`KnowledgeTagsSettingsView`, `.settings(.knowledgeTags)`: the family's tags with counts and colors (`KnowledgeTagIcon`;
  the context menu's *Color*, `KnowledgeTagColorMenu`), editors add one before any file
  has it (*Add tag*: `POST …/knowledge/tags`, listed with "No files"; the scan, letter and editor suggestions offer it too),
  rename / remove them, the footer names the linked folders' files that kept one), `KnowledgeTrashView` (*Recently
  Deleted*), the *New* chip and badge, `KnowledgeHistoryView` (*History*: the versions with when, who, size; open, share,
  editors restore). `ImportBackup`: the Trash is safe to empty once the status'
  `lastAt` and `databaseAt` are later than the last original trashed (server clock) and nothing is `pending`.
  **Finder and Files** (`apple/OhanaFiles/`, targets `OhanaFiles` / `OhanaFiles-macOS`, bundle id
  `de.fa-krug.Ohana.Files`): an `NSFileProviderReplicatedExtension`; `FilesExtension.swift` only adapts,
  `Logic/` (compiled into the app too, for the tests) does the work. Two rules in `FilesProvider`: nothing
  is lost (changed on both sides: the server's stays, the device's becomes "Name (Conflict Device Date)"; an
  edit of a deleted file goes up as a new one; deleting outside the Trash trashes, emptying the Trash only hides
  it on that device: the extension never calls `DELETE`), and every call can be
  repeated (the system replays them after a crash). No folders: making one is refused (`FilesRefusal.folder`, it stays on the device), a move into another folder isn't sent and the item is answered back at the root (`FilesAnchor.version` 2).
  An item's tags are its tags (in the family's color, `FilesItem.tagColors` → `FinderTags.tagData`, `TagColor` in
  `Shared/FinderTags.swift`; else a color tag's own), then its people's names that aren't a tag already (`FilesItem.finderTags`, no color);
  colors Finder gives tags new to a file go up as `tagColors` (`FilesTemplate.tagColors`, `FilesPatch` / `FilesUpload`);
  a tag edit is sent as `finderTags` (`FilesPatch`) when the server sends `people`, else as `tags`; uploads of new
  files, copies (a conflict copy with the item's `finderTags`), scans and the inbox send the list as both
  (`FilesUpload.setFinderTags`), the folder move only `tags`. `noSuchItem` takes the file off the device: only
  once `missing` has asked whether the family's files are there at all (a 404 may be the module off).
  Which error lets a change wait, retry or stay: `FilesProblem`, `FilesRecovery`. `FilesAnchor.version` up when an item's mapping
  changes. The app adds one domain per family (`Core/Files/`: `FilesDomains`, the rules in `FilesPlaces`,
  the framework behind `FilesPlatform`; not the demo, off in tests), its id random (the relay sees it), what it
  stands for in the Keychain (`FilesDomainMap`: server, account, family, state; no App Group). A domain is
  removed only on signing out or for another account / a family left, after its uploads got 8 s: on iOS what isn't
  uploaded goes with it, so the user is asked; the Mac keeps it in a folder (`FilesNotices` says where). A
  401, the module off or a silent server only let it wait. `FilesPush` (PushKit `.fileProvider`) registers with relay and server
  without asking the user; besides, `signal` on becoming active, after the app's changes and every 15 min.
  The Mac's search asks `GET /families/{id}/search` (`FilesSearch`). An unsigned Mac build can't show the files (Keychain group); the iOS
  simulator can (the place has to be turned on in Files first): try changes there, the tests fake the system.
  The linked folder (`Core/Knowledge/`, phase 12; members, module on, not the demo:
  `FamilyContext.knowledgeAvailable`; what changes it only editors, `knowledgeEditable`: reading in,
  scans filed into the folder, *Read Again*, *Leave Out*, *Write Summary Again*, the index section of
  Settings → Knowledge; a viewer links only the family's own folder, to open the originals and let
  the assistant look at pages, `KnowledgeLinkDecision.decide(canChange: false)`: just `.use`, else
  `.notFamilysFolder`): `KnowledgeFolder` links the family's folder per server and
  family (a security-scoped bookmark in `UserDefaults`; choosing reads or writes the marker
  `.ohana-knowledge.json`, `KnowledgeLinkDecision`: another family's marker, another folder of the
  family, or a folder another device reads throw `KnowledgeFolderError`, chosen again with
  `accepted`; a server folder another device reads is then replaced, `POST /knowledge/folder
  {replace: true}`, and a device whose manifest / upload gets 404 checks the folder and becomes
  `.replaced`: it stops until a folder is chosen again), `KnowledgeWalker` lists it (hidden files,
  packages, all symbolic links and files over 100 MB skipped; a folder it can't list fails the run,
  nothing sent; NFC paths, Finder tags, iCloud placeholders by their real name),
  `KnowledgeHashCache` (path + size + mtime → SHA-256; size only for a file not on the device; a
  hash whose text failed to read isn't read again) hashes only what changed, a file it can't hash
  is still listed, with its last hash or `hash: null`; iCloud loads files on the Mac as needed, on
  iOS only off Low Data Mode and expensive networks, up to 300 MB a run (`KnowledgeDownloads`), and
  they're evicted again once read, `KnowledgeText` reads the text by page
  (PDFKit, Vision OCR, images, txt / md / rtf / html, `NSAttributedString`'s formats; nil: this
  device can't, another may; `readerVersion` 2 for PDFs / images, sent as `reader`, the hash
  cache's read failures keyed by it). Scanned pages (`KnowledgeOCR.swift`): an upright
  `RecognizeTextRequest` first, its baselines voted by characters (−90° → `.left`, +90° →
  `.right`, 180° → `.down`), then `RecognizeDocumentsRequest` in that orientation: tables as
  Markdown tables in reading order (`KnowledgeOCRLayout.swift`, pure; the page isn't judged: every page
  goes to the AI wherever it reads them). After an upload of a PDF or image the
  indexer sends every page as an upright JPEG (≤ 2000 px, ≤ 20) to `…/pages/{page}/scan` when status
  `scans` (asked lazily, kept 5 min; `KnowledgeScanStatus.capture`, which wants `aiConsent.allowed` too), with `force` for *Read Again with the
  Assistant* (`KnowledgeIndexer.reread(path:assistant:)`, `reread: true`; *Read Again* without the
  assistant); a 4xx stops that document's scans, an outage retries (`sentScans`). The scanner's own
  `enqueue` sends no images. `KnowledgeUploadQueue` keeps the uploads on disk (by path; removed by
  path + hash; a refusal drops, an outage waits with backoff; a file changed since it was hashed
  waits for the next run, never a run at once), all in Application Support `Ohana/Knowledge/<server>/<family>/`
  (written off the main actor, in order, nothing after *Change* / *Remove* / sign out; removed on
  sign out / pairing and by *Remove from This Device*). `KnowledgeIndexer` (one per
  family, `FamilyContext.knowledge`, observable `phase` / `lastRun` / `unreadable` / `waiting`)
  walks, hashes, sends the manifest (with the device's name), then reads and uploads what the
  server asks for; one run at a time. Triggers: `AppModel.indexKnowledge()` at launch, on becoming
  active, on reconnecting and every 15 min on the Mac (each family at most every 5 min),
  `FamilyContext.indexKnowledge(force:)`, `enqueue(file:pages:)` for a scan with its
  text (see Scanning). Settings → Knowledge without files on the server (`Features/Knowledge/KnowledgeSettingsView.swift`, `.settings(.knowledge)`; with them `KnowledgeServerSettings.swift`: only *Inbox*,
  `KnowledgeInboxSection`: choose / change / remove, its state, what stayed; while the old folder moves, that
  folder with the move's progress; and *On the Server*: files, size, new, being read):
  the folder (`.fileImporter`, the conflict as an alert offering to use it anyway), the index
  (`GET /knowledge/status` through `api.cached`, with unreadable files, the last manifest's time and
  device; one progress bar, `KnowledgeWorkProgress` kept on the indexer (`work`): what's left is the
  device's uploads plus the status's `working` (`countWorking`: pending documents, ready ones with
  scans the worker will transcribe, with `cards` ones whose card waits), the total the most left since
  it was last nothing, at least *Read All*'s files; reloaded every 5 s while something's left).
  No buttons: everything is read by itself (an older version's *Read All*,
  `KnowledgeIndexer.readAll(summaries:)`, a job `KnowledgeReadAll` kept in `read-all.json` beside the
  queue until done: a run that queues every hashed file with `reread`, failed reads included (its
  `total` the bar's); the server writes each card anew as its file comes in: an upload with `reread`
  and the very text of a ready document puts its card back to pending (the earlier one showing)
  while cards are made, unless `scansChecked` (its page images follow and their transcriptions reset
  it); only for a server without `working` does the app still `POST /knowledge/cards {all: true}`
  once the queue is empty (a refusal ends it); a lost connection retries with the uploads' backoff (`resume`, also `retryNow` on reconnecting),
  a restart's first run picks it up, `runIfDue` doesn't wait for the interval while its files are
  unread; the documents list doesn't poll for a card rewritten while its earlier summary shows). Wherever
  status `scans`, cards are written and every page of PDFs / images goes to the family's AI: only once an editor
  allowed it (`KnowledgeConsentSection`, `KnowledgeConsentHint`).
  The knowledge base page (`Module.knowledge`, ⌘9; shown where `FamilyContext.isEnabled(.knowledge)` /
  `AppModel.isEnabled` say `knowledgeAvailable`, `ServerInfo.isEnabled` only says the server has it;
  in the demo read-only, `Demo+Knowledge.swift`; settings, folder, indexing and Spotlight only with
  `knowledgeOnDevice`): `Features/Knowledge/KnowledgeView.swift`, `GET /knowledge/documents`
  (`KnowledgeDocumentQuery`: a tag (from `/knowledge/tags` with counts: a list in a column beside the documents from `tagColumnFrom`, narrower one menu chip), a person (`/household`'s members), *Show Left Out* = `status=excluded`, *New* (`new=1`, editors); `nextCursor` pages;
  no search field of its own: documents are found by the search page), a list in a 680 pt column
  (`KnowledgeView.columnWidth`, the filter chips' bar as wide), rows made to be skimmed
  (`KnowledgeDocumentRow`): a title from the name (`KnowledgeWording.title`: no extension, no leading
  date or family member's name, `_` as spaces) with the date (`KnowledgeWording.date`: a date the
  name starts with, else `docDate`, else the file's; the list's order) beside it, one line of badges,
  whose it is (`MemberIcon` and name) and tags (`context`: not the tag naming the person); nothing
  more (the summary is on the document's page); empty: no folder on this device nor on the server → Settings → Knowledge, else
  "Nothing read yet". Another query starts from `.idle` (never the last one's documents under it),
  answers for an older query are dropped; a refresh asks for as many as are loaded (≤ 200,
  `KnowledgeDocumentsPage.refreshed`), so it keeps the pages; it reloads on becoming active, after the
  indexer's runs and on `didChange(.knowledge)` (with status, tags, members), and polls every 15 s
  (documents only, while active) while something shown waits for the worker. `KnowledgeDocumentView`: path as a breadcrumb, date, person, tags, its
  status (failed: `error`; "Summary is being written" while `/knowledge/status` `cards`; a failed
  card: `cardError` quietly and *Write Summary Again*, `POST …/{id}/card`), summary and facts
  ("Summary" with sparkles, "By the assistant"; each fact keeps its quote and page) (a tap opens the original at the fact's page and quote), the values (by their `group`; value and unit, range, note, own date, page; a tap opens the original at their page), the text by page (collapsed;
  a route's page open, its quote marked; pages in `aiPages` marked "Read by the assistant", open /
  failed `scans` noted quietly); *Open Original*, More: *Show in Finder* (Mac), *Read Again* (this
  device reads the file again; needs the file on the server or the folder here) / *Read Again with the Assistant* (with
  `scans`; every page to the AI), *Leave Out* (confirmed) / *Include Again*. Routes `AppRoute.knowledgeDocument(id:page:quote:)`,
  `/f/{id}/knowledge[/{documentId}[?page=]]`; links in the assistant's answers and tool results keep
  their query (`AppRoute.parse(url:)` / `parse(link:)`). *Open original* (`FamilyContext.original(of:)`: from the server through `FilesCache` for a document with a `nodeId`, else from the folder; `Core/Knowledge/KnowledgeOriginal.swift`,
  `Features/Knowledge/KnowledgeOriginalView.swift`: `KnowledgeOriginalOpener` + `.knowledgeOriginal(_:)`;
  `KnowledgeOriginalSource.fetch` is the one way to a copy, also for **sharing** (`KnowledgeSharing.swift`,
  everyone's): `KnowledgeShareBatch` (the list's *Select*; ≤ 50 files / 500 MB, equal names numbered, the
  missing ones named, the rest shared) and `KnowledgeFileDrag` (a row dragged into another app: an
  `NSItemProvider` that loads when dropped; its copy stays 2 min)):
  the folder's bookmark + the path (`locate`: each part compared NFC, an iCloud placeholder by its
  real name), copied coordinated (iCloud loads it; `KnowledgeOriginalLoader`, off the main actor: the copy
  blocks a GCD thread of its own, and Cancel and a 120 s timeout end the wait whether or not
  `NSFileCoordinator.cancel()` frees it (a late copy is deleted); a file not on the device fails at
  once while offline) into the temporary directory within the security scope, the copy deleted when the
  viewer closes (and `KnowledgeOriginals` swept at launch); a PDF in PDFKit at the page with the quote marked
  (found off the main actor before the viewer opens, `KnowledgePDFHighlight.locate`; `KnowledgeQuoteMatch`: the words in order, whitespace, case, accents and punctuation ignored, else
  its first 8, 5, 3 words; on its page, then the pages beside it), anything else in Quick Look; no
  folder here (or missing, replaced) → an alert offering Settings → Knowledge.
  Sources in the assistant (`Features/Assistant/AssistantSources.swift`): an answer item's `sources`
  (`AssistantItem.assistant(text:sources:)`) turn its `[[k:<n>]]` markers into chips "[1]" (numbered
  by the sources' order; `AssistantSourceMarkers`: placeholders through the Markdown, then links
  `ohana-source://n`; markers without a source and one still streaming at the end hidden) with a
  "Sources" list below; a tap shows `AssistantSourceSheet` (the quote with its `excerpt` marked and
  scrolled to; *Open Original* at the page and *Show in Knowledge Base* mark the excerpt, else the
  quote's first words, `AssistantSourceExcerpt`; a 404 is the document gone, or no access when
  `/knowledge/status` is refused too, `AssistantSourceAvailability`). The search tab's `knowledge` hits open the document at their `page`.
  The recipe editor (`RecipeEditorView`, `RecipeEditorModel`) offers the recipe's ingredients while a
  step's instruction is typed (`RecipeStepSuggestions`: above the keyboard on iOS, below the text on the
  Mac; those the word at the caret begins, else all, `RecipeStepCompletion`), until the steps have used them
  up; picking one completes the text and takes all that's left, half or a typed amount into the step. The
  instruction is a text view of its own (`RecipeStepTextView`, UIKit / AppKit, TextKit 1; its rules: `RecipeStepText`): the step's
  ingredients are highlighted objects in it, which the cursor passes over and which are deleted as a whole,
  out of the step too. Nothing more is stored: they're found by name as whole words (`mentions`). A picker in one of its form rows is a `RecipeRowPicker` (iOS opens a
  plain one with a tap anywhere in the row); quantity fields are filled with `RecipeQuantity.input`
  (never grouped: "1.000" would be read as 1).
  The cook view (`MealsCookView`) turns durations in a step's
  text into timer links (`StepDurations`, English and German); `CookTimers` (app-wide, kept in
  `UserDefaults`) schedules a time-sensitive local notification per timer (shown in the
  foreground too: the notification center's delegate is `PushNotifications`) and keeps one Live Activity for all running
  timers (iOS: `apple/Shared/CookTimerAttributes.swift`, drawn by the widget extension
  `apple/OhanaWidgets/`, the XcodeGen target `OhanaWidgets` embedded in `Ohana`). The same
  extension has the Home Screen / Lock Screen widgets (also `OhanaWidgets-macOS`, desktop widgets
  in the Mac app, without the Live Activity; one bundle id `de.fa-krug.Ohana.Widgets`; both
  nonisolated by default and compiling `Shared/`, `Core/Widgets/WidgetFeed.swift`,
  `Core/Support/Day.swift`, `DesignSystem/Tints.swift` and `Localizable.xcstrings`): Today,
  Tomorrow, Tonight's dinner, Appointment found (Lock Screen families on iOS only).
  They show the family the app shows: the extension reads `SharedConnection` (no App Group
  either), loads `GET /families/{id}/overview?today=` into a `WidgetSnapshot` and keeps the last
  one in its own container for when the server can't be reached (`WidgetStore`; the modules the
  server has off are a Keychain item the app writes). `App/WidgetSync.swift`: `AppModel` writes
  those modules and reloads the widgets after loading the account, on a family switch and on
  sign out, `FamilyContext.didChange` (debounced 3 s) and the background reload them too;
  timelines every 30 min plus each of today's event ends and midnight. Taps open `ohana://f/{id}/…`
  (`/calendar/{YYYY-MM-DD}` is a day of the calendar in `AppRoute.parse`). German strings: per-module
  `apple/Localization/*.de.json`, merged into `Resources/Localizable.xcstrings` by
  `apple/scripts/merge-localizations.py` (`--check` in CI). Build/test: `apple/README.md`; CI:
  `.github/workflows/apple.yml` (on `apple/**` changes only the strings check on Linux; the macOS
  unit tests and the iOS build only when run by hand, as macOS runners cost ten times as much).
  Release: App Store Connect / TestFlight, one bundle id `de.fa-krug.Ohana` for both platforms;
  built and uploaded by Xcode Cloud (`apple/ci_scripts/ci_post_clone.sh` runs XcodeGen); version
  from `MARKETING_VERSION` (the plists say `$(MARKETING_VERSION)`), build numbers Xcode Cloud's;
  `Resources/PrivacyInfo.xcprivacy` declares the `UserDefaults` use. Steps in `apple/README.md` → Releasing.
  Keeping the Mac smooth: the assistant panel floats over the page instead of an inspector beside it
  (an inspector laid out the whole window at every step of its slide), stays built while closed
  (first built a moment after the launch, `AssistantPresentation.built`, not during it)
  (`AssistantPanel(visible:)`: closed, invisible, no hit testing, no toolbar items, no ask requests,
  not a viewer of the chat) and has its buttons in a header of its own, not in the toolbar; the
  chat takes the width its scroll view offers it (`.frame(minWidth: 0, maxWidth: .infinity)` on the
  content: never the scroll view's measured frame, which a classic scroll bar widened by itself
  without end, nor `containerRelativeFrame`, which in the overlay took the window's); every page (`AppShell`) and the panel take any size
  (`.frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)`), so the window
  doesn't measure them for its smallest size — never a frame or a custom `Layout` around the tab
  view itself (that lays out without end); no `ViewThatFits` in a toolbar; no width in a page's
  state where a flag will do; the calendar's year grid is one `Canvas` (`CalendarYearDays`).

## Conventions

- **Always consider the assistant** for every new feature and every schema change: can it read
  the new data and act on it (its tools in `lib/assistant/tools/`, their filters and result
  columns, the system prompt in `chat.ts`), do its changes return undo steps, and are viewers
  and `allow_writes: false` still limited to the reading tools? A feature the user can't ask the
  assistant about is unfinished.
- **A new server-wide setting goes into `lib/settings/schema.ts`** (a leaf with its default, range and
  description; the admin API and the app's administration show it), read through `serverSettings()` /
  `getSettings(db)` where it is used, so a change applies without a restart. Never a new `process.env`
  read, except for a secret or something needed before the database opens.
- Tests use an in-memory database with all migrations (`lib/test/db.ts`), factories in
  `lib/test/factories.ts` (appointments: `lib/test/appointments.ts`), fixtures in
  `tests/fixtures/`, and a software passkey (`lib/test/authenticator.ts`) so WebAuthn flows
  run against the real verification. Nothing in tests touches the network (fake clients,
  injected `send` / sources).
- Keep env names clear of Vite/Vitest's: the public URL is `APP_URL` (Vitest sets `BASE_URL`).
- Deploy: every push to `main` is a release: CI publishes `ghcr.io/fa-krug/ohana:latest`
  (+ `:main`, `:sha-<7>`) and redeploys fa-krug's server; no release tags (see the `deploy`
  skill and docs/self-hosting.md). `version` in `server/package.json` is only bumped for a
  notable change; the image reports `<version>+<commit>`.

<!-- leuchtfeuer:begin (generated by Leuchtfeuer; edits inside are replaced) -->
## Leuchtfeuer checks before every commit

This repository commits a Git pre-commit hook (`.githooks/pre-commit`) that runs `leuchtfeuer precommit`:
Gitleaks on the staged diff plus fast linters on the staged files. Only findings on changed lines
block a commit; the pipeline still judges the merge request.

* Activate it once per clone (all worktrees): `sh .githooks/pre-commit install`. Claude Code sessions do this
  automatically through the SessionStart hook in `.claude/settings.json`.
* Never bypass it with `git commit --no-verify`, and never commit a secret: remove it and ask for it
  to be rotated.
* Fix a finding, or suppress it on (or above) the line with a reason:
  `leuchtfeuer:ignore <tool>:<rule> <reason>`.
* `leuchtfeuer precommit -v` reruns the check with details.
<!-- leuchtfeuer:end -->
