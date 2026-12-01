# Self-hosting the website and API

The website and API are one Cloudflare Worker (`web/`): the React site as static
assets, and the Hono API under `/api`. It stores account and session metadata in D1
and track files in R2. This guide takes a fork from nothing to a deployed Worker and an
iPhone app that syncs to it.

Placeholders below: `<account>` is your Cloudflare account, `<prefix>` your reverse-DNS
bundle prefix (for example `com.example.madegood`), `<host>` the hostname your Worker is
served on (a custom domain, or `<worker>.<subdomain>.workers.dev`). Never commit real
account IDs, resource IDs, team IDs or secrets (AGENTS.md).

## Checklist

| Step | Where | Section |
|---|---|---|
| 1. Run it locally | your machine | [Local development](#local-development) |
| 2. Create D1, R2 and the queues | Cloudflare | [Cloudflare resources](#cloudflare-resources) |
| 3. Set the JWT secret | Cloudflare | [Secrets and settings](#secrets-and-settings) |
| 4. Apply migrations and deploy | Cloudflare | [Deploying](#deploying) |
| 5. Optional: deploy from GitHub Actions | GitHub | [Deploying from GitHub Actions](#deploying-from-github-actions) |
| 6. App IDs and Sign in with Apple | Apple Developer | [Apple setup](#apple-setup) |
| 7. Point the app at your API | `apps/apple/Config` | [The iPhone app](#the-iphone-app) |
| 8. TestFlight | App Store Connect, GitHub | [docs/releasing.md](releasing.md) |

## Local development

No Cloudflare account is needed. Wrangler emulates D1, R2 and Durable Objects locally.

```sh
pnpm install
pnpm -C web db:migrate:local   # create the local D1 tables
echo "JWT_SIGNING_KEY=$(openssl rand -base64 48)" >> web/.dev.vars
pnpm -C web dev                # http://localhost:5173, API under /api
```

Local development and tests run on workerd, Cloudflare's runtime, which supports
macOS, Linux and Windows (x64). `pnpm -C web test` runs the API tests against local D1
and R2.

A simulator build of the app can sync to the local Worker: set
`MADEGOOD_API_URL = http:/$()/127.0.0.1:5173/api` in `apps/apple/Config/Local.xcconfig`
([The iPhone app](#the-iphone-app)). Sign in with Apple needs a signed build and your
bundle ID in `APPLE_AUDIENCES`.

## Cloudflare resources

```sh
cd web
pnpm exec wrangler login
pnpm exec wrangler d1 create madegood
pnpm exec wrangler r2 bucket create madegood-tracks
pnpm exec wrangler queues create madegood-postprocess
pnpm exec wrangler queues create madegood-postprocess-dlq
pnpm exec wrangler queues create madegood-exports
```

Put the printed `database_id` into `web/wrangler.jsonc` **in your deployment copy
only**, or let `scripts/cloudflare-config` fill it in at deploy time (below). The
upstream repository keeps the placeholder IDs (`00000000-…`).

The Worker also declares a Durable Object (`VoyageLive`, for live Voyage sharing). It
is created by the first `wrangler deploy`, from the `migrations` block in
`wrangler.jsonc`; there is nothing to create by hand. Live sharing is off unless
`VOYAGE_LIVE_LOCAL=1` (local development only for now).

Create a dedicated preview Worker and D1 database named `madegood-preview` and an R2
bucket named `madegood-tracks-preview`. They can live in the same Cloudflare account as
production. Preview code gets bindings to the staging resources only, and the
publisher that supplies those bindings runs from protected `main`. Preview builds
run without a Cloudflare credential. Previews use no queue
([Upload post-processing](#upload-post-processing)).

## API rate limits

The bindings in `web/wrangler.jsonc` enforce approximate limits per Cloudflare
location. [Workers Rate Limiting](https://developers.cloudflare.com/workers/runtime-apis/bindings/rate-limit/)

| Binding | Budget | Routes |
|---|---|---|
| `AUTH_RATE_LIMIT` | 60 requests per minute per client IP (`CF-Connecting-IP`) | `POST /api/auth/apple`, `POST /api/auth/refresh`, and the web Apple sign-in entry, callback and refresh |
| `SESSION_UPLOAD_RATE_LIMIT` | 1,200 requests per minute per authenticated user ID | `PUT /api/sessions/:id` and `PUT /api/sessions/:id/track` share the budget |

An upload takes two requests, so the upload budget covers about 600 complete
sessions per minute before retries. Auth requests without `CF-Connecting-IP` share
one fallback bucket. When a binding declines a request, the API returns `429` with
`error: rate_limited` and `Retry-After: 60` (seconds). The iPhone upload queue uses
that delay when retrying and keeps its credentials if token refresh is throttled.
Account exports keep their separate daily budget.

Cloudflare uses the configured namespace numbers at deployment. With
`scripts/cloudflare-config`, the local placeholders are replaced with stable
numbers derived from the D1 database IDs. PR previews share the staging counters.
This uses the existing D1 secrets in GitHub Actions. If you fill in the config
by hand, assign a distinct positive integer string to each binding in each
environment in your deployment copy. Each number must be unused by other
rate limit bindings on the same Cloudflare account.

## Secrets and settings

Secrets are set with `wrangler secret put`, and locally in `web/.dev.vars` (gitignored).

| Name | Kind | Purpose |
|---|---|---|
| `JWT_SIGNING_KEY` | secret | Signs API access tokens (HS256) and derives refresh-token successors. At least 32 characters of randomness. |
| `APPLE_AUDIENCES` | var in `wrangler.jsonc` | Comma-separated Sign in with Apple audiences for the apps: your iOS bundle ID, `<prefix>`. |
| `APPLE_WEB_CLIENT_ID` | var in `wrangler.jsonc` | Your Sign in with Apple **Services ID** for the website. Empty turns web sign-in off. |
| `APP_VERSION` | var in `wrangler.jsonc` | Shown by `GET /api/health` and in the site footer. |
| `SHARING` | dashboard or `.dev.vars` | `on` makes sharing available: unlisted and public sessions, public profiles and live voyage links. Unset (the default, and production today) keeps every session private and hides sharing on the website and iPhone. Migration `0018_sharing_unavailable` made everything private once; switching it off again after turning it on needs another such migration (`web/src/server/lib/sharing-available.ts`). The iPhone hides its Sharing screen separately (`SessionSharing.isAvailable`). |
| `VOYAGE_LIVE_LOCAL`, `VOYAGE_PRIVATE_LOCAL` | `.dev.vars` only | `1` turns on the Voyage prototypes for local development and tests. Leave unset when deployed. |

```sh
cd web
openssl rand -base64 48 | pnpm exec wrangler secret put JWT_SIGNING_KEY
openssl rand -base64 48 | pnpm exec wrangler secret put JWT_SIGNING_KEY --env preview
```

Each environment gets its own key. Changing `JWT_SIGNING_KEY` invalidates outstanding
access tokens; clients get a new one with their refresh token, so nobody is signed out.
A refresh token replayed within 30 s across the change counts as reuse and signs that
user out.

Sign-in fetches Apple's public keys from `https://appleid.apple.com/auth/keys` and
caches them in memory for an hour. Sign in with Apple identity-token verification uses only public keys.

### Enable WeatherKit wind

Shared-session wind is optional. In the Apple Developer portal, open **Certificates,
Identifiers & Profiles**. Under **Identifiers**, create a **Services ID** or choose
one already registered to your team, and record its identifier. Under **Keys**,
register a key with **WeatherKit** enabled, download its `.p8` file, and record
its Key ID. Find your Team ID in the Apple Developer account's membership details.
Use the same team for the key and Services ID. See [Apple's WeatherKit setup guide](https://developer.apple.com/documentation/weatherkitrestapi/request-authentication-for-weatherkit-rest-api).

Set these four Worker secrets from `web/`:

| Secret | Value |
|---|---|
| `WEATHERKIT_PRIVATE_KEY` | Entire downloaded `.p8` file, including the PEM delimiters |
| `WEATHERKIT_KEY_ID` | Key ID shown for the WeatherKit key |
| `WEATHERKIT_TEAM_ID` | Apple Developer Team ID |
| `WEATHERKIT_SERVICE_ID` | Registered Services ID identifier |

```sh
pnpm exec wrangler secret put WEATHERKIT_PRIVATE_KEY < /path/to/key.p8
pnpm exec wrangler secret put WEATHERKIT_KEY_ID
pnpm exec wrangler secret put WEATHERKIT_TEAM_ID
pnpm exec wrangler secret put WEATHERKIT_SERVICE_ID
```

Set them directly on the production Worker. Leave WeatherKit disabled on previews by
default: pull-request code can read and transmit every binding available to the preview
Worker. If preview wind is required, create a separate WeatherKit key and Services ID,
install only those preview-specific values with `--env preview`, and never reuse the
production private key. For local development use the same names in the gitignored
`web/.dev.vars`, with the key quoted as multiline PEM or with escaped newlines. With any
value missing, session detail responses omit wind. Upload post-processing runs
independently of WeatherKit.

During a migration from an older setup, delete every old preview Worker version and
alias so none remains reachable with its prior bindings. If the production WeatherKit
key was ever installed on a preview Worker, rotate the production key and revoke the old
key in Apple Developer; removing a Worker secret does not invalidate a copied key.

## Deploying

```sh
cd web
pnpm exec wrangler d1 migrations apply DB --remote
pnpm deploy                     # vite build && wrangler deploy
curl https://<host>/api/health  # {"status":"ok","version":"…","db":"ok"}
```

The Vite plugin bakes the environment's bindings into the build output, so select the
environment when **building**, not only when deploying. Apply initial migrations to the
shared preview database from a trusted checkout of `main`, using your operator
credential with D1 edit. Verify the account, database name, and staging ID before
applying migrations. The D1 API token permission covers the account.

From the repository root of the deployment checkout, set `D1_PREVIEW_DATABASE_ID`
and `CLOUDFLARE_ACCOUNT_ID` to the preview resources. Fill in the ID before running
Wrangler:

```sh
scripts/cloudflare-config --environment preview web/wrangler.jsonc
pnpm -C web exec wrangler d1 migrations apply DB --remote --env preview
```

Bootstrap the preview Worker once from a trusted checkout with a provisioning
credential that can create Workers: `CLOUDFLARE_ENV=preview pnpm -C web deploy`.
Use that Worker's own signing key, and keep its variables and secrets preview-only.
GitHub publishes subsequent PR versions with the separate preview publish credential.

To serve the site on your own domain, add a custom domain to the Worker in the
Cloudflare dashboard (Workers → your Worker → Settings → Domains and routes). Web
sign-in needs a stable HTTPS hostname registered with Apple ([Apple setup](#apple-setup)).

## Deploying from GitHub Actions

Use the GitHub workflows for MadeGood deployments. Keep Cloudflare Workers Builds
disconnected for MadeGood so branch code has only one path to deploy.

- `preview-build.yml` builds same-repository PRs without environment secrets.
  `preview-publish.yml` runs from the default branch, verifies the current PR head
  using GitHub metadata, and treats the build artifact solely as upload data. It
  generates its own Wrangler config from `main`, with no PR-supplied config, install
  or build step. It uploads the version and links
  `pr-<number>-madegood-preview.<subdomain>.workers.dev` in the PR.
  Both workflows must exist on `main` before automatic publishing can run.
  Branch changes to Wrangler bindings or compatibility settings take effect in hosted
  previews only after those settings reach `main`. Check the Preview publish workflow
  in Actions if the PR comment does not link to a preview for its current commit.
  All PR previews share `madegood-preview` (D1) and `madegood-tracks-preview` (R2).
  Use synthetic data only.
  Preview versions cannot apply Durable Object migrations, so the preview environment
  has no Durable Object bindings. Closing a PR leaves the shared database in place.
- Operators apply staging migrations from `main` as a separate step. The production job
  builds, creates missing post-processing queues, applies migrations to production D1,
  then deploys production.

**One public address.** Set `CANONICAL_ORIGIN` in `web/wrangler.jsonc` (production `vars`)
and `VITE_CANONICAL_ORIGIN` in the production build step of `.github/workflows/deploy.yml` to
your custom domain (for example `https://madegood.example`). Pages on any other host, such as
the `workers.dev` address, move there; `/api` answers on every host. With a custom domain you can
also turn the production `workers.dev` address off (`"workers_dev": false` in `wrangler.jsonc`,
as this repository does) — then point the deploy workflow's health check at your domain. Register that domain and `https://<domain>/api/auth/web/apple/callback` on the
Sign in with Apple Services ID, and point `MADEGOOD_API_URL` at `https://<domain>/api`.

Configure two GitHub environments under Settings → Environments:

- `preview` allows only the protected `main` branch. Disable administrator bypass.
  The trusted publisher is the only workflow that uses its upload token. Scope the
  token to the individual `madegood-preview` Worker with Workers Editor and grant no
  D1 API permissions. Create the Worker before provisioning this token. An account-wide
  Workers token in the production account is not a substitute.
- `production` allows only the protected `main` branch. Add required reviewers and
  prevent self-review when more than one production operator is available.

Store these as **environment secrets**, never repository or organization secrets:

| Environment | Name | Value |
|---|---|---|
| `preview` | `CLOUDFLARE_PREVIEW_API_TOKEN` | Worker publish token for `madegood-preview` |
| `preview` | `CLOUDFLARE_PREVIEW_ACCOUNT_ID` | Cloudflare account that houses the staging resources |
| `preview` | `D1_PREVIEW_DATABASE_ID` | ID of staging D1 `madegood-preview`, distinct from production `madegood` |
| `preview` | `D1_PRODUCTION_DATABASE_ID` | ID of production D1 `madegood`, used only to reject an accidental production binding |
| `production` | `CLOUDFLARE_PRODUCTION_API_TOKEN` | Production-account token with Workers Scripts, D1 and Queues edit |
| `production` | `CLOUDFLARE_PRODUCTION_ACCOUNT_ID` | Production Cloudflare account ID |
| `production` | `D1_DATABASE_ID` | The production account's `madegood` database ID |

Use fresh, distinct API tokens for these environments; do not copy the legacy token.
Verify the GitHub environment ref restrictions before installing the tokens. Look up
both D1 IDs by name in the account inventory. If the production database is replaced,
update its ID in the preview environment as part of the production cutover.
Before merging the workflow change, initialize the shared staging database from
protected `main` so the first PR preview can use it. Perform this cutover while the
old deployment is allowed to fail closed:

1. Cancel every queued or running **Deploy** and **Deploy cleanup** workflow run. GitHub
   reads repository and organization secrets when a run is queued, so deletion alone
   does not remove a value already attached to a run.
2. Delete `CLOUDFLARE_API_TOKEN` and the legacy account/database ID secrets at repository
   scope. If an organization secret supplied any of them, remove this repository's access
   there too.
3. Revoke the legacy Cloudflare token at Cloudflare. A token copied from a workflow
   remains valid after its GitHub secret is deleted.
4. Only after revocation, use the Cloudflare dashboard or a separate owner credential to
   inventory and delete **every** D1 database named `madegood-pr-*` in the old Cloudflare
   account, including databases for pull requests that are still open. Revocation before
   this final sweep prevents an already queued old workflow from recreating a database.
   Those old previews stop working during the cutover; rerun their preview deployment
   with the updated workflow to use the shared staging database. If a separate preview
   account was used during an interim cutover, inventory and remove its obsolete
   `madegood-pr-*` databases after taking its D1 credential out of PR runs.

The workflows intentionally do not fall back to the legacy names. The account and
database IDs are stored as secrets so GitHub masks them in public workflow logs.

`scripts/cloudflare-config --environment preview|production` writes only that
environment's database and rate limit namespace IDs into the runner's copy of
`web/wrangler.jsonc`, leaving the repository placeholders in place.
Set the `JWT_SIGNING_KEY` secret on both Workers once by hand (above).

## Database migrations

- The schema lives in `web/src/server/db/schema.ts` (Drizzle).
- `pnpm -C web db:generate` writes a new SQL file to `web/migrations/`, the folder
  `wrangler d1 migrations apply` reads. Never edit a migration that has been applied;
  add a new one. Databases record them as done and skip a rewritten file.
- Migrations are applied with Wrangler only. The tests apply the same files.
- Apply staging migrations after they land on protected `main` using the manual
  preview migration command above. Keep the operator's D1 credential out of the PR
  build and publisher. Test unmerged migrations locally or in CI, or use a disposable
  database for a hosted test that needs the new schema. A PR preview's runtime can
  change the shared staging data and schema. If staging must be rebuilt, replace its
  database, update `D1_PREVIEW_DATABASE_ID` in the `preview` environment, apply `main`
  migrations, and redeploy the previews that should use the replacement.
- Production applies migrations just before deploying the new code, so the version
  already running must keep working with the new schema. Change the schema in steps:
  add new columns or tables first (expand), deploy code that uses them, and only drop
  or rename old ones in a later release (contract).
- After changing API routes, run `scripts/generate-openapi` and commit
  `openapi/openapi.json`; the Swift client is generated from it.

## Upload post-processing

After a track upload (`PUT /api/sessions/:id/track`) the Worker sends a message to the
`madegood-postprocess` queue (binding `POSTPROCESS`), and the same Worker consumes it
(`src/server/lib/postprocess.ts`). The consumer reads the stored track and saves:

- the bounding box of the whole track and a 5-character start geohash (owner only);
- the bounding box of the fixes others may see, with privacy zones cut out exactly as
  in the shared track, which is all anyone else ever gets;
- the first and last GPS fix times: the whole track's for the owner, and separately
  the first and last fix others may see, which is all they get.

The session's `processing` field reports `pending`, `done`, `too_large` or `invalid`.
Tracks above the shared-track caps (8 MiB inflated or 500,000 fixes) are `too_large`
and get no derived data. Tracks uploaded before post-processing existed report `none`
until they are uploaded again.

**Idempotency.** Each message names the session, its upload revision and the stored
track's ETag. Every write requires the row to still hold that exact track, so duplicate
deliveries, older revisions, replaced tracks and deleted sessions are dropped. After
attaching a track, the upload reads the stored object back and moves the row to its
ETag if a concurrent upload of the same revision replaced it, so the row always names
the object R2 holds and the queued message is for those bytes. An upload whose bytes
were replaced that way answers 412 `track_replaced`, never success, so the client sends
it again. A new upload or a newer revision clears the derived data at once.

**Privacy zones.** Every zone change bumps the owner's `users.zones_version` in the same
D1 batch and clears the public bounds and times. The public track data records the
version it was cut at, is written only while that version is still
current, and is served only while it matches, so nothing computed without a zone is
shown once the zone exists. The change then queues one `user` message, which requeues
that user's sessions 50 at a time (follow-up messages carry a cursor), and records it
in `users.zones_queued_version`. If that message cannot be queued, the change stays
marked pending: the user's next track upload or zone change queues it, and a cron
sweep (`triggers.crons`, every 30 minutes) queues any that are left. Adding a zone that
cannot be queued is undone and answers 503; removing one answers 503 but needs no
retry. Removing a zone that does not exist changes nothing.

**Retries and dead letters.** A D1 or R2 failure is retried after 30 s, 1, 2, 4 and 8 minutes. After 5 retries the message moves to
`madegood-postprocess-dlq`, which has no consumer: inspect it in the dashboard (Queues
› madegood-postprocess-dlq) and, once the cause is fixed, either re-upload the track
or send the message body back to `madegood-postprocess`. A dead letter holds only IDs (session,
account, revision, track ETag); Cloudflare deletes it when the queue's message retention
ends (4 days by default; the privacy policy relies on that, so do not raise it without
updating the policy). Messages that can never
succeed (an invalid track, a malformed message) are acknowledged, not retried.

**Without a queue.** Preview versions cannot set queue consumers, so `env.preview` has
no queue. Without the `POSTPROCESS` binding the Worker processes each upload right after
responding (`waitUntil`): one attempt, no retries, no dead letters, and a zone change
reprocesses at most 20 sessions (a `waitUntil` gets about 30 s). The others show no
public data until their next upload or zone change. A self-hosted copy can drop the
`queues` block the same way.

### What is sent to Apple Weather

A session detail view can request wind from Apple while the session is Public or
Unlisted and its privacy-cut bounds and fix times are current. The Worker checks
visibility, account and session deletion, and the current track and zones before
calling Apple and again before serving the result. A missing secret, unavailable
result, timeout or rate limit leaves the session page available with wind omitted.

Each GET to `weatherkit.apple.com/api/v1/weather/en/<latitude>/<longitude>` sends:

- the center of the session's public track bounds, after privacy zone cuts, rounded
  to a 0.1° grid (about 11 km);
- `hourlyStart` and `hourlyEnd` as whole UTC-hour boundaries derived from the first
  and last visible GPS fixes. The requested samples span the hour before the start
  through the hour after the end, with an exclusive end boundary and WeatherKit's
  historical and forecast limits;
- `dataSets=forecastHourly`, `timezone=UTC`, and `Accept: application/json`;
- `Cache-Control: no-cache` and `Pragma: no-cache`, added by the Worker runtime
  to bypass its automatic HTTP cache;
- a Bearer JWT containing the deployment's Apple key, team, and Services ID
  identifiers and the token's issue and expiry times. The Worker signs the JWT
  locally and retains the private key in its secret binding.

The request carries no MadeGood account or session ID, track, title, exact fix
coordinates or exact fix timestamps. Apple Weather supplies modelled values for
the area. The session page displays these with Apple Weather attribution and the
not-for-navigation label.

The Worker holds the derived hourly wind result in `caches.default` for three hours
solely to speed repeat views. The key uses the coarse cell and UTC hour range, so
reloads, query strings, and other sessions in the same cell and range can reuse the
entry. A lookup that returns no wind backs off for two minutes using an empty cache
entry. Cache misses are limited to two per minute per cell and five per minute total
at each Cloudflare location. These are approximate local limits. Apple's monthly
quota is shared with the iPhone app. See [Apple's WeatherKit terms, Attachment 8](https://developer.apple.com/support/terms/apple-developer-program-license-agreement/#attachment-8)
and [Workers rate limiting](https://developers.cloudflare.com/workers/runtime-apis/bindings/rate-limit/).

Wind from WeatherKit stays out of D1, R2, KV, and account exports. Migration 0013
clears earlier wind estimates and retains the empty `sessions.wind_json` column
so the D1 migration remains compatible with the previous Worker during rollout.
It discards any legacy wind writes that finish between migration and deployment.

## Account export

Settings → Export all my data on the website runs a background job
(`src/server/lib/export-job.ts`):

- `POST /api/me/exports` first inserts the job in one conditional statement (the account
  active, no export running, fewer than three started in the last day), then freezes a
  snapshot (every session's ID, upload revision, track
  key and ETag; every voyage and leg) as JSON in R2 under the user's prefix
  (`users/<id>/exports/<export>/snapshot.json`) and records the job in D1 (`export_jobs`).
  Concurrent requests cannot get past either limit. A failure after the snapshot is
  written deletes it again.
- Each message on `madegood-exports` (batch size 1) claims its step in D1 with an
  attempt token (a claim is protected for 10 minutes), builds one ZIP part into an R2
  multipart upload under a key that includes the token, and commits it by compare-and-swap;
  an attempt that lost its claim deletes only its own objects, and the job's cursor moves
  only from a committed part's listing. Documents come first (sessions in files of 250,
  looked up by the frozen IDs and written one compact JSON line per session, the stored
  summary embedded as is), then tracks by their frozen key and ETag. See
  [Account export format](formats.md#account-export). A part stops at 500 MiB, 400 items or
  700 storage calls, then queues the next step. A track replaced since the snapshot is
  exported at its current version (noted in `manifest.json`); one that is gone, and a
  session document over 256 KiB, is listed in `errors.json`. The job reports how many
  items were left out (`omitted`), and the README names them at the top.
- A failure after a part commits never deletes that part. A job whose snapshot could not
  be deleted after a failed start is kept as failed until the sweep deletes its objects.
- The last step writes part 1 (README, account, privacy zones, manifest, errors) and marks
  the job ready for 7 days.
- The cron sweep deletes expired parts, re-sends the step of a job untouched for 30
  minutes (a lost message), and fails a job still unfinished after 12 hours. Rows of
  expired and failed jobs go after 30 days.
- Without the `EXPORTS` binding (previews), steps run after the response with `waitUntil`
  for up to 20 s, and the sweep continues the rest, so large exports are slow there.
- Account deletion removes the export objects with the rest of the user's prefix, and the
  job rows in its first pass (the account is locked by then, so no new job starts); a step for an account that is gone or being deleted stops and
  deletes what it wrote.

## Apple setup

Needs an Apple Developer Program membership.

1. **App IDs.** In Certificates, Identifiers & Profiles, register explicit App IDs for
   `<prefix>`, `<prefix>.watchkitapp`, `<prefix>.widgets` and
   `<prefix>.watchkitapp.complications`. Enable HealthKit on the first two and Sign in
   with Apple on the first ([docs/releasing.md](releasing.md)).
2. **Services ID for the website.** Create a Services ID (for example
   `<prefix>.web`), enable Sign in with Apple, choose `<prefix>` as its primary App ID,
   add `<host>` as a domain and register the return URL
   `https://<host>/api/auth/web/apple/callback`. Apple requires HTTPS and a registered
   hostname, so per-PR preview URLs cannot sign in unless each is registered.
3. **Configure the Worker.** Put `<prefix>` in `APPLE_AUDIENCES` and the Services ID
   in `APPLE_WEB_CLIENT_ID` in your `wrangler.jsonc` (both environments), then deploy.

Grouping the Services ID with the app's primary App ID makes Apple use the same user
identifier for both, so someone who signed in on the iPhone gets the same account on
the web.

## The iPhone app

Copy `apps/apple/Config/Local.xcconfig.example` to `Local.xcconfig` (gitignored) and
set:

```
DEVELOPMENT_TEAM = <your team ID>
BUNDLE_ID_PREFIX = <prefix>
MADEGOOD_API_URL = https:/$()/<host>/api
```

`$()` stops xcconfig reading `//` as a comment. The app only accepts an `https` URL, or
`http` to `127.0.0.1` or `localhost`. With `MADEGOOD_API_URL` empty, the app has no
account or sync: it records, saves to Health and exports as usual, all on device.

Then `mise install`, and in `apps/apple`: `tuist install && tuist generate`.

**TestFlight.** [docs/releasing.md](releasing.md) covers the workflow, secrets and App
Store Connect setup. The CI runner has no `Local.xcconfig`, so a TestFlight build gets
`MADEGOOD_API_URL` from the protected `release` environment's
`RELEASE_MADEGOOD_API_URL` secret. The checked-in value remains empty, so local builds
have no sync unless `Local.xcconfig` supplies it. A fork also needs `BUNDLE_ID_PREFIX`
in that file or passed to `scripts/testflight` as a build setting.

## Data and deletion

- D1 holds users (Apple's user identifier, a handle, an optional display name, units,
  default visibility), hashed refresh tokens, session metadata and summaries, data
  derived from tracks (bounds and fix times; see
  [Upload post-processing](#upload-post-processing)), and privacy zones. R2 holds each session's gzipped track v1 under the user's prefix.
- `DELETE /api/me` (with the account's ID in the body) marks the account deleting and
  revokes sign-ins and hides its shared sessions, profile and live voyage data at once.
  It then deletes the user's rows, live voyage shares and every R2 object under their prefix
  (202). Anything that fails is retried by the scheduled
  sweep (the `triggers.crons` entry in `wrangler.jsonc`), which also deletes the account
  record once 20 minutes have passed. A deletion that keeps failing backs off (1 minute,
  doubling, at most 6 hours) so others still run; after 8 failed passes each failure is
  logged as `{"event":"account_deletion_failing"}` in the Worker console.
  Without the cron trigger (previews) the data is still removed by the request, and the
  account record goes the next time that Apple ID signs in after the 20 minutes; until
  then the Apple ID stays reserved. The record also waits until every upload record of the
  account is older than 15 minutes, so a late upload's object is collected first.
- Every write (sessions, tracks, privacy zones, voyages, live sharing, post-processing,
  refresh tokens) requires the account to be active in the same SQL statement, so nothing
  authorized before a deletion lands after it.
- Track objects: every upload attempt writes its own key
  (`sessions/<id>/track.v1.r<revision>.<attempt>.gz`). Keys no row names any more go into
  `pending_r2_deletes` in the same D1 batch as the change that detaches them, and an
  upload records its key before writing it (and unrecords it when it attaches). Every
  deletion first claims the record with a conditional update and deletes the object only
  if it won; an upload attaches only while its record is unclaimed (else it answers 503
  `upload_expired` and the app uploads again), so no cleanup can delete an attached object.
  A claim is never released: if R2 reports a failed delete (it may have deleted anyway),
  the record stays claimed and a collector retries once the 10-minute claim lapses. An
  upload that did not attach deletes its own object before answering; if that fails, its
  key is recorded again (the ledger does not depend on the account row). Detached
  tracks are deleted at once; recorded uploads that never attached are collected after 15
  minutes by later uploads of the user and by the cron trigger. Fixed-key tracks from
  before per-upload keys (`track.v1.gz`, `track.v1.r<revision>.gz`) that a failed cleanup
  left behind are found by listing the session's prefix on its next upload. Account deletion collects
  all of the user's recorded keys, inside or outside their prefix.

## Worker logging

MadeGood's Worker console emits a warning or error level and a fixed event code.
It discards caught errors in full, including messages, stacks, causes and SQL parameters.
Console events carry no account or session identifiers (including hashes), profile
fields, Apple subjects, coordinates, tokens, request bodies, URLs, headers or client IPs.
Cloudflare receives the client IP at ingress. The auth limiter uses `CF-Connecting-IP`
as its rate-limit key without writing it to the app's storage or console.

The shipped `wrangler.jsonc` disables Workers observability and Workers Logpush. With
these settings the deployment does not persist Workers Logs or traces or export Workers
trace events through Logpush. There is no `head_sampling_rate` override. If observability
is enabled with default logging settings, Cloudflare samples at 100% and stores invocation
records (including HTTP methods, full request URLs and related request and response
metadata), custom console events and uncaught exceptions. Cloudflare documents retention
of 3 days on Workers Free and 7 days on Workers Paid under its legacy pricing and a
default of 7 days under the Observability pricing starting December 1, 2026.
[Workers Logs](https://developers.cloudflare.com/workers/observability/logs/workers-logs/) ·
[Cloudflare Observability pricing](https://developers.cloudflare.com/observability/pricing/)

An operator can still open a real-time tail, whose platform events can include the full
request URL, request headers and Cloudflare request metadata. Zone-level HTTP logging
and Logpush jobs are separate settings. Depending on their configuration, they can
record client IPs and selected request headers, with retention set by the product or
external destination. Check those settings in the Cloudflare dashboard for your
deployment. [Real-time logs](https://developers.cloudflare.com/workers/observability/logs/real-time-logs/) ·
[HTTP request fields](https://developers.cloudflare.com/logs/logpush/logpush-job/datasets/zone/http_requests/)

Cloudflare's zone-level Security Analytics is available independently of these Worker
settings. It shows sampled incoming requests by default and can filter by source IP
and URI. Cloudflare documents retention up to 31 days on Free, Pro and Business
and up to 90 days on Enterprise.
[Cloudflare Security Analytics](https://developers.cloudflare.com/waf/analytics/security-analytics/)
