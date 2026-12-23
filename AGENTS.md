# AGENTS.md

Conventions for coding agents (and people) working in this repository.
[docs/PLAN.md](docs/PLAN.md) is the source of truth for scope, stack, architecture,
and phases. The stack in PLAN.md §2 is decided; do not swap libraries or frameworks
without an issue that changes the plan first.

## Layout

```
apps/apple/        Tuist project: iOS app, watchOS app, widgets, Shared/ code, Config/
packages/WaterKit/ Pure-Swift package: models, filters, analyzers, track codec, CLIs
packages/SyncKit/  Pure-Swift device sync core: records, stamps, merge, sealed envelope, keys
site/              Static website: public/ (HTML, CSS, images) + an assets-only wrangler.jsonc
fixtures/          Small anonymized sessions + ground-truth labels
scripts/           anonymize-track, fetch-fixtures, site checks and replay, CI helpers
docs/              Plan, formats, metric definitions, website, own builds
```

Directories appear as Phase 0 lands; check that a path exists before relying on it.

## Commands

Run the checks for every area you touch before you push.

| Area | Command (from the repo root unless noted) |
|---|---|
| WaterKit tests | `swift test --package-path packages/WaterKit` |
| SyncKit tests | `swift test --package-path packages/SyncKit` (CryptoKit on macOS, swift-crypto on Linux; CI runs both) |
| Replay a session | `swift run --package-path packages/WaterKit waterkit-replay <path>` |
| Anonymize a track | `scripts/anonymize-track <in> <out>` (`--labels <labels.json>` for reviewed stroke labels) |
| Label strokes | `scripts/label-strokes draft <recording> <out>`, then `score <recording> <labels.json>` (see fixtures/README.md) |
| Apple project | `mise install` (pins Tuist), then `cd apps/apple && tuist install && tuist generate --no-open` |
| Apple build | see the `apple` job in `.github/workflows/ci.yml` for the exact `xcodebuild` lines |
| Apple unit tests | in `apps/apple`: `xcodebuild test -workspace MadeGood.xcworkspace -scheme MadeGood -only-testing:MadeGoodTests -destination 'platform=iOS Simulator,name=<iPhone>'` (CI runs them on every pull request that touches `apps/apple`) |
| Apple UI tests | in `apps/apple`: `xcodebuild test -workspace MadeGood.xcworkspace -scheme MadeGoodWatch -destination 'platform=watchOS Simulator,name=<watch>'`, and `-scheme MadeGood -only-testing:MadeGoodUITests` with an iPhone simulator. They launch the apps with `-demoSession` (a synthetic route, no permissions); export screenshots with `xcrun xcresulttool export attachments` |
| Site install | `pnpm install` |
| Site lint/format | `pnpm check` (Biome: HTML, CSS, JSON) |
| Site checks | `scripts/check-site` (assets-only config, links, preview packaging) |
| Site replay | `scripts/generate-site-replay` writes `replay.css`, `track.svg` and two paths in `index.html`; never edit those by hand (docs/site.md) |
| Site dev server | `pnpm -C site dev` (local only, no Cloudflare account) |
| TestFlight version choice | `scripts/test-next-version` (after changing `scripts/next-version`) |
| TestFlight's Watch UI check | `scripts/test-watch-ui-gate` (after changing `scripts/watch-ui-gate`, `scripts/ui-test-shards` or the UI jobs in `ci.yml`); `GITHUB_REPOSITORY=esaueng/madegood scripts/watch-ui-gate origin/main` shows whether main could upload (read-only, needs `gh`) |
| Privacy tests | `python3 -m unittest discover -s .github/privacy -p 'test_*.py'` (after changing workflows or `site/wrangler.jsonc`) |

Each row works once the Phase 0 task that adds it has merged. If a command fails
because its files don't exist yet, say so rather than inventing a replacement.

## Rules

- **Units:** SI everywhere internally (m, s, m/s, degrees true, m/s² for
  acceleration). Convert only at display time.
- **Speed:** use Doppler speed (`CLLocation.speed`), never speed derived from
  position differences. Max speed is a windowed best (2 s, 10 s), never one fix.
- **Sync crypto:** SyncKit is the only code that seals, opens or names sync records, and
  `docs/formats.md` (Sync envelope v1) is its contract. Never send a record to a transport
  in any other form, and never log keys, record IDs or plaintext from it. Only the iPhone
  app links SyncKit (the watch hands sessions to the phone); see `docs/device-sync.md`.
- **WaterKit stays pure Swift:** no Foundation-on-Darwin-only APIs, no CoreLocation,
  HealthKit, CoreMotion, or Combine. It must build and test on Linux.
- **Formats are contracts:** the raw recording format and track v1 are versioned
  (see `docs/formats.md`). Changing a field means bumping the version and keeping a
  reader for the old one.
- **On device:** there is no MadeGood server, API or account (#336). Recordings leave a
  device only through the user's own end-to-end encrypted sync (docs/PLAN.md §7) or a
  file the user shares. The watch hands sessions to the phone.
- **Session IDs are device-generated UUIDs**, so sync is idempotent.
- **Privacy:** sessions are private by default. Never commit real coordinates,
  dates, device names, or personal identifiers; anonymize fixtures with
  `scripts/anonymize-track`.
- **No secrets or account IDs in the repo:** Apple team IDs go in the gitignored
  `apps/apple/Config/Local.xcconfig`; Cloudflare account IDs and tokens live only in
  GitHub environment secrets (docs/site.md). `site/wrangler.jsonc` stays assets-only
  under the name `madegood-site`; never deploy to the old `madegood` Worker.
- **Generated files:** do not hand-edit the Tuist-generated Xcode project (it is not
  committed).
- **Tests:** add a regression test with every bug fix. Metric changes must keep the
  accuracy thresholds in PLAN.md §5 passing on the fixture set. Do not loosen a
  threshold to make a test pass.
- **Labels:** routes and charts are "not for navigation"; never present OpenSeaMap
  or NOAA data as official charts.

## CI

`.github/workflows/ci.yml` uses `scripts/ci-changes.sh` on pull requests, merge
groups and pushes to main. Keep the required CI, DCO and privacy checks. Biome runs
on every change. Site checks share its install. Fixture anonymization runs on every
main push and on WaterKit changes. Both packages run Linux tests when affected and
also macOS tests on main. Changes to either package's sources or manifest trigger
the app build and iPhone unit tests. CI routing changes select every area.

Run the full simulator UI suites with Actions > CI > Run workflow on your branch
for UI changes and before releases. Manual runs select all areas. Check the UI
jobs separately because they do not gate `CI`.
A TestFlight upload does need the Watch ones: `scripts/watch-ui-gate` refuses it unless every
Watch job (`Watch 1 of 3 UI tests` and so on) passed in the newest run with a result for the
same app, package and CI content (docs/releasing.md "Watch UI tests before an upload"). A
watch app crash fails its job even if the test passes on its retry; don't file one as flaky.
If the Watch jobs start to read another file, add it to `RELEVANT` in that script.
A new push to a pull request cancels its older run; runs on `main` are never cancelled.
The iPhone and Watch UI tests run in shards of about equal run time: `scripts/ui-test-shards
plan` shows them, new test classes join one automatically, and the `UI test shards` job
fails if a class is in no shard or in two; each UI job also checks the classes in the
built test bundle against the plan. To change the number of Watch shards, change
`WATCH_SHARD_COUNT` and the Watch entries in `ci.yml` together. Refresh the script's timings from the job logs when
a shard nears its timeout. The UI jobs' simulator helpers (`scripts/ci-simulator.sh`)
have their own test: `scripts/test-ci-simulator`.

## Pull requests

- One focused change per pull request, branched from `main`, squash-merged.
- Sign off every commit (`git commit -s`); a DCO check enforces it.
- Label each pull request `release: major`, `release: minor`, `release: patch` or
  `release: none` for the version the next TestFlight build takes (docs/releasing.md
  "Versions"). Only the owner chooses major.
- Describe what changed, why, and how it was tested; list anything left unverified
  (for example, behavior only testable on a physical watch).
