# The website (madegood.app)

madegood.app is a static site: plain HTML and CSS in `site/public/` (landing page,
`/privacy`, `/support` and a 404 page), with no build step, scripts, cookies,
analytics or third-party requests. Cloudflare serves it as static assets of an
assets-only Worker named **`madegood-site`** (`site/wrangler.jsonc`): no Worker code,
bindings, routes or account IDs. MadeGood has no API or server (docs/PLAN.md, #336).

`site/public/_headers` sets the security headers (a `default-src 'none'` Content
Security Policy, no referrer, no framing). `/privacy` serves `privacy.html`, and
`/privacy.html` redirects to `/privacy`. The iPhone app's Settings → About → Privacy
Policy opens `<MADEGOOD_SITE_URL>/privacy` (`apps/apple/Config/MadeGood.xcconfig`).

## Working on the site

```sh
pnpm install
pnpm check                # Biome: formats the HTML, CSS and JSON, lints CSS and HTML
pnpm -C site dev          # local server on workerd, no Cloudflare account needed
scripts/check-site-config # the config is still assets-only and named madegood-site
```

You can also open the HTML files directly; links between pages use root paths such as
`/privacy`, so they work only when served.

Keep the privacy policy (`site/public/privacy.html`) in step with what the apps do, and
with the App Store privacy answers in [app-store.md](app-store.md). Its page history on
GitHub is the policy's version history.

## Deploying from GitHub Actions

- `deploy.yml` runs on pushes to `main` that touch `site/` (or by hand). It checks the
  config with `scripts/check-site-config`, runs `wrangler deploy` in `site/`, and checks
  that `/`, `/privacy` and `/support` answer on the Worker's `workers.dev` address.
- `preview-build.yml` runs on same-repository pull requests that touch `site/`. It has no
  credentials and only packages `site/public/` as an artifact: nothing is installed,
  built or run.
- `preview-publish.yml` runs from the default branch after a successful preview build. It
  verifies the current PR head using GitHub metadata, treats the artifact solely as
  upload data (`scripts/prepare-preview.py` accepts only the site's file types and
  refuses Worker code, Wrangler configs and control files other than `_headers`), writes
  its own Wrangler config from `main`'s `site/wrangler.jsonc`, and uploads a preview
  version of the separate assets-only Worker **`madegood-site-preview`** with
  `wrangler versions upload --preview-alias pr-<number>`. It links
  `pr-<number>-madegood-site-preview.<subdomain>.workers.dev` in the PR. Changes to these
  workflows take effect only once they reach `main`.

Keep Cloudflare Workers Builds disconnected, so branch code has only one path to deploy.

Configure two GitHub environments under Settings → Environments:

- `preview` allows only the protected `main` branch. Disable administrator bypass. The
  trusted publisher is the only workflow that uses its upload token. Scope the token to
  the individual `madegood-site-preview` Worker with Workers Editor. The preview Worker
  has no bindings or secrets.
- `production` allows only the protected `main` branch. Add required reviewers and
  prevent self-review when more than one production operator is available.

Store these as **environment secrets**, never repository or organization secrets:

| Environment | Name | Value |
|---|---|---|
| `preview` | `CLOUDFLARE_PREVIEW_API_TOKEN` | Worker publish token for `madegood-site-preview` |
| `preview` | `CLOUDFLARE_PREVIEW_ACCOUNT_ID` | Cloudflare account that houses the preview Worker |
| `production` | `CLOUDFLARE_PRODUCTION_API_TOKEN` | Production-account token that can deploy `madegood-site` (Workers Scripts edit) |
| `production` | `CLOUDFLARE_PRODUCTION_ACCOUNT_ID` | Production Cloudflare account ID |

The account IDs are stored as secrets so GitHub masks them in public workflow logs. The
workflows intentionally do not fall back to other secret names.

### One-time setup for the static site

The maintainer does these by hand; no workflow does them.

1. In the preview account, create the Worker `madegood-site-preview` (for example a
   first deploy of `site/` under that name from a throwaway checkout, or Create Worker in
   the dashboard), and enable its Version URLs (`preview_urls: true` in that first
   deploy's config, or Settings → Domains & Routes → Preview URLs in the dashboard):
   `site/wrangler.jsonc` turns them off for production, and `versions upload` keeps the
   Worker's setting, so without this the preview alias never gets a URL. Then scope
   `CLOUDFLARE_PREVIEW_API_TOKEN` to that Worker. Until then, **Preview publish** fails and
   PRs get no preview link.
2. The first production deploy creates `madegood-site` with the existing production
   token. Afterwards, narrow that token to the `madegood-site` Worker (Workers Editor)
   and drop its D1 and Queues permissions.
3. Delete the environment secrets nothing uses any more: `D1_DATABASE_ID` (production),
   `D1_PREVIEW_DATABASE_ID` and `D1_PRODUCTION_DATABASE_ID` (preview), and
   `RELEASE_MADEGOOD_API_URL` (release).

### Moving madegood.app to the new Worker

Also a manual step for the maintainer, after the first successful **Deploy**:

1. Open the `workers.dev` address from the Deploy run and check `/`, `/privacy` and
   `/support`.
2. In the Cloudflare dashboard, remove the custom domain `madegood.app` from the old
   `madegood` Worker (Settings → Domains & Routes), then add it to `madegood-site`. The
   old API stops answering on madegood.app at that moment, which ends sync for any old
   TestFlight build that still uses it.
3. Check `https://madegood.app/privacy` and the privacy link in the iPhone app.
4. Optionally turn the `workers.dev` address off (`"workers_dev": false`); then point the
   deploy workflow's check at `https://madegood.app`.

`site/wrangler.jsonc` has no routes, so `wrangler deploy` leaves a custom domain added
in the dashboard in place; check the Worker's domains after the next deploy.

### The old API Worker

The removed backend's Cloudflare resources are untouched by this repository: the
production Worker `madegood` (with the `VoyageLive` Durable Object class, two queue
consumers and a cron), the `madegood-preview` Worker, their D1 databases, R2 buckets,
queues and secrets. **Never deploy to the name `madegood`** from this repository:
deploying it without its classes needs a `deleted_classes` migration, which destroys the
data. `scripts/check-site-config` refuses any other name, code or bindings, and a privacy
test keeps `wrangler delete`, `deleted_classes`, `wrangler d1`, `wrangler r2`,
`wrangler queues` and `wrangler secret` out of every workflow.

Retiring those resources, and what happens to data that test users uploaded, is a
separate decision for the maintainers. When the old Workers are retired, also revoke the
WeatherKit private key their secrets held in Apple Developer: removing a Worker secret
does not invalidate a copied key.

### Replacing a token

1. Cancel every queued or running **Deploy** and **Preview publish** workflow run. GitHub
   reads secrets when a run is queued, so deleting a secret does not remove a value
   already attached to a run.
2. Delete the old secret, for example a legacy repository-scope `CLOUDFLARE_API_TOKEN`.
   If an organization secret supplied it, remove this repository's access there too.
3. Revoke the legacy Cloudflare token at Cloudflare. A token copied from a workflow
   remains valid after its GitHub secret is deleted.
4. Create a fresh token with the scope above and store it as the environment secret.
   Never copy an old token into a new secret.

## Forks

A fork can serve its own copy: change `name` in `site/wrangler.jsonc` (and
`NAME` in `scripts/check-site-config`), the GitHub and contact links in the pages, and
set `MADEGOOD_SITE_URL` in the app's `Local.xcconfig` to the fork's site. Any static
host works; the files need no server.
