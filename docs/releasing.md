# Releasing the apps to TestFlight

The iPhone app, with the watch app and widget extensions inside it, goes to TestFlight
from GitHub Actions ([`testflight.yml`](../.github/workflows/testflight.yml)). It uses
`xcodebuild` and automatic signing with an App Store Connect API key, so there are no
profiles or fastlane setup to maintain. The one certificate it needs is a long-lived Apple
Development identity stored as a protected environment secret (step 7 below).

## Shipping a build

- **First:** the Watch UI tests must have passed for this code
  ([below](#watch-ui-tests-before-an-upload)), or the workflow refuses to upload.
- **Then:** Actions → TestFlight → Run workflow (needs write access). The version is
  chosen for you; the run's **bump** input can raise it (see [Versions](#versions)).
- To pin a version yourself, push a matching tag from main's tip
  (`git tag v1.2.0 && git push origin v1.2.0`; only the owner can create `v*` tags), or
  raise `MARKETING_VERSION` in `apps/apple/Config/MadeGood.xcconfig` and merge.
- The **build number** (`CFBundleVersion`) comes from the UTC time of the build
  (`20261117.91530` for 09:15:30). Each upload gets a new build number, including re-runs
  on the same commit.

The workflow uploads only main's current tip. A release tag must point at that tip too.

Apple processes an upload in about 10–30 minutes; the **Internal** TestFlight
group has automatic distribution on, so its testers get the build without further
steps.

The apps talk to no MadeGood server, so a build needs no API address or other
deployment setting (#336).

## Watch UI tests before an upload

The simulator UI suites run on demand and don't gate merges, so the workflow's first job,
**Require passing Watch UI tests**, checks them before the job that holds the release
secrets starts ([`scripts/watch-ui-gate`](../scripts/watch-ui-gate)). It exists because
TestFlight 1.1.0 shipped a watch crash the suite had caught (#418). The upload job checks
again before it uses any secret, because it may start much later: it waits for the release
approval, and **Re-run failed jobs** keeps the first job's earlier result.

To pass it, run Actions → CI → Run workflow on `main` (`gh workflow run ci.yml --ref main`,
about 2 hours, because GitHub runs only a few Macs at once), wait for all its Watch jobs
(**Watch 1 of 3 UI tests** and so on, each 50 to 70 minutes), then start TestFlight. The
other jobs of that run don't matter to the check. A run on a pull request's branch works
too if the branch is up to date with `main`, because what must match is the content, not
the commit:

- **Compared:** the path, mode and blob hash of every file in `apps/apple/` and
  `packages/`, `.github/workflows/ci.yml`, `scripts/ci-simulator.sh`,
  `scripts/pick-simulator`, `scripts/ui-test-shards`, the mise configuration and
  `.gitattributes`. A later merge that changes only docs, the site or other scripts keeps
  the pass; one that changes any of these, iPhone code included, needs a new run.
- **Which runs count:** manual (`workflow_dispatch`) runs of this repository's `ci.yml`
  among its 100 newest. Starting one needs write access. Pull request runs never count.
- **What passes:** every Watch job of the newest run with a result for matching code must be
  a success. How many there must be comes from `WATCH_SHARD_COUNT` in
  [`scripts/ui-test-shards`](../scripts/ui-test-shards), not from the run. A newer run with
  a failed, unfinished, missing, repeated or unexpected Watch job refuses the upload even if
  an older run passed. A run whose Watch jobs were canceled or skipped, even some of them,
  has no result unless another of them failed or is unfinished.
- **A lost Mac:** GitHub sometimes loses the Mac during a job ("The hosted runner lost
  communication with the server", #426) and reports the job as failed. **Re-run failed jobs**
  repeats the failed jobs, and their new results replace the old ones.
- An API error or an unexpected answer refuses the upload; run the workflow again.
- **Not covered:** the suite tests a Debug build with demo data on a simulator, and
  TestFlight archives Release. A fault only in Release, or only on a real watch, passes.

Each Watch job retries a failing test once. A test that passes on its retry counts as a
pass, unless the app crashed or its process was lost in either try: that fails the job.

**Override:** if a known flaky test blocks an urgent build, tick **Override: upload even
though the Watch UI tests have not passed for this code** (`skip_watch_ui_gate`) when
starting the workflow. It is off by default, applies to that run and its re-runs, and puts
a warning in the run summary for whoever approves the release. Read the failures first:
#418 was filed as flaky.

**Tags:** a pushed `v*` tag has no inputs, so it is always checked. To override for a tagged
version, run the workflow by hand from the tag:
`gh workflow run testflight.yml --ref v1.2.0 -f skip_watch_ui_gate=true`.

## Versions

The **version** (`CFBundleShortVersionString`, `1.2.0`) is chosen on every run by
[`scripts/next-version`](../scripts/next-version), from what merged since the last upload:

- Each upload is recorded as a `testflight/<version>` tag on the commit it was built from,
  by a separate job once the upload succeeds. Tags can't be moved or deleted, so the
  newest one behind main is the last version uploaded.
- Each pull request merged since then asks for a bump with a label: `release: major`,
  `release: minor`, `release: patch` or `release: none`. Label a pull request when you
  open it:

  | Label | When |
  |---|---|
  | `release: major` | A new edition of the app; chosen by the owner, never by default |
  | `release: minor` | A new feature or a visible redesign of a screen |
  | `release: patch` | A fix, a performance gain, a small visible change |
  | `release: none` | Nothing a tester would notice |

- An unlabeled pull request counts as a patch when it changes what ships (the app, watch
  and widget sources, `Config/`, `Project.swift`, or the package sources and manifests),
  and as nothing when it only changes tests, docs, the site or CI.
- The largest bump wins: two patches and a minor from 1.2.3 make 1.3.0, and a major
  makes 2.0.0.
- With nothing to bump, the run reuses the last version with a new build number.
- The **bump** input (patch, minor or major) raises the result to at least that bump.
  Use it for the first build after an App Store release when nothing that ships has
  changed: App Store Connect closes a released version to new builds.
- A higher `MARKETING_VERSION` in the xcconfig wins, and so does a `v*` tag that started
  the run. A tag older than the recorded version or the xcconfig's fails the run.
- Before the first `testflight/*` tag, the base is the xcconfig version at the commit of
  the last TestFlight run whose upload succeeded on main. With no such run, the build
  takes the xcconfig version, raised by the **bump** input if one is chosen.

The xcconfig's `MARKETING_VERSION` is otherwise only the version of local builds; it
doesn't follow the uploads.

## Voyages

`MADEGOOD_VOYAGES` is a Swift compilation condition (`voyagesCondition` in
[`apps/apple/Project.swift`](../apps/apple/Project.swift)). It was set in Debug only for
1.0 (#138), and is set in Debug and Release since TestFlight 1.1, so TestFlight builds
have the Voyages tab, voyage recording and its recovery at launch, routes, charts, the
voyage log and Voyages > Instruments, for the Phase 5 device checks (PLAN §8, the exit
criteria). The iPhone's location, motion, microphone, speech-recognition and Local
Network purpose strings describe Voyages (docs/app-store.md, "Purpose strings").

The App Store listing, review notes and screenshots still leave Voyages out; update
them before submitting a build with Voyages for review (docs/app-store.md, item 12).

To hide Voyages in Release again, remove `voyagesCondition` from the Release
configuration, take the Voyages wording back out of the iPhone purpose strings, and
restore the Release expectations in `PhoneVoyagesAvailabilityUITests` and
`VoyageLaunchDelegateTests`. Existing voyage legs, including interrupted recordings,
stay on disk.

## Publish the landing page download link

> [!IMPORTANT]
> Release checklist: **add the App Store link to the landing page as soon as App Review
> approves a version** and it is live. Until then the page says "Coming soon to the App
> Store" and has no download button.

In `site/public/index.html`, replace the words "Coming soon to the App Store" inside the
`<p class="soon">` under the comment that marks the App Store link with the
`https://apps.apple.com` product link, and run `pnpm format`. The **Deploy** workflow
publishes it when the change merges ([site.md](site.md)). For a public beta before launch, a
`https://testflight.apple.com` invite works the same way, labeled **Join the TestFlight
beta**.

## One-time setup (for a fork or a new team)

1. In Certificates, Identifiers & Profiles, register explicit App IDs for
   `<prefix>`, `<prefix>.watchkitapp`, `<prefix>.widgets` and
   `<prefix>.watchkitapp.complications`. Enable HealthKit on the first two and WeatherKit
   on the first ([below](#enable-apple-weather-on-the-iphone-app-id)).
2. In App Store Connect, create the iOS app with bundle ID `<prefix>` and an internal
   TestFlight group.
3. In GitHub Settings → Rules → Rulesets, create an **active tag ruleset** targeting
   `v*`. Enable **Restrict creations**, **Restrict updates**, and **Restrict deletions**,
   and grant bypass only to the trusted release operators. Create this ruleset before
   adding any release secrets. A `v*` environment allowlist by itself does not stop a
   collaborator from tagging an unmerged commit.
4. In GitHub Settings → Environments, create `release`. Require a reviewer, prevent
   self-review, disable **Allow administrators to bypass configured protection rules**,
   and allow deployments only from the `main` branch and `v*` tags. Before approving a
   tagged deployment, the reviewer must compare the pending workflow run's exact commit
   SHA with the current protected `main` SHA. Re-runs retain the original run SHA even if
   a tag later moves, so repeat this check for every approval and reject stale runs.
   Release secrets are unavailable until these rules pass, so a branch-controlled
   workflow cannot read them merely by deleting its in-file guard.
5. In Users and Access → Integrations → App Store Connect API, generate a **new** team key with
   the **Admin** role and download the `.p8` (Apple allows one download). Admin is
   required: Xcode signs with a cloud-managed distribution certificate, and App Store
   Connect refuses that to App Manager keys ("Cloud signing permission error"). Keep the
   key only in the protected `release` environment, and revoke it if it might have leaked.
6. Add these `release` environment secrets:

   | Secret | Value |
   |---|---|
   | `RELEASE_APPLE_TEAM_ID` | Team ID (developer.apple.com → Membership) |
   | `RELEASE_APP_STORE_CONNECT_KEY_ID` | The key's ID |
   | `RELEASE_APP_STORE_CONNECT_ISSUER_ID` | Issuer ID shown above the keys |
   | `RELEASE_APP_STORE_CONNECT_API_KEY` | Contents of the `.p8`: `gh secret set --env release RELEASE_APP_STORE_CONNECT_API_KEY < AuthKey_XXXX.p8` |

7. Create and store a **new** Apple Development identity for archiving. Each runner starts with an empty
   keychain, and without an identity automatic signing creates a new Apple Development
   certificate on every run, until the account reaches Apple's limit and archiving fails
   ("Your account has reached the maximum number of certificates"). Create the certificate
   once (Xcode → Settings → Accounts → Manage Certificates → + → Apple Development, or
   from a CSR in Certificates, Identifiers & Profiles), export it with its private key as
   a `.p12` with a password, then:

   ```sh
   base64 -i signing.p12 | gh secret set --env release RELEASE_APPLE_SIGNING_P12
   gh secret set --env release RELEASE_APPLE_SIGNING_P12_PASSWORD
   ```

   The workflow imports it into a throwaway keychain and deletes that keychain after the
   run; the export step still signs with the cloud-managed distribution certificate. The
   certificate expires after a year: make a new one, update both secrets, and revoke the
   old certificate. If runs already filled the account, revoke the extra Apple Development
   certificates named "Created via API" first.

   A fork with its own prefix also sets `BUNDLE_ID_PREFIX` (see
   `apps/apple/Config/Local.xcconfig.example`); the workflow would need it passed as a
   build setting.

Keep the `.p8` in a password manager or `~/.appstoreconnect/private_keys/`, never in the
repository. Before merging the workflow change, cancel every queued or running
**TestFlight** run, delete the legacy repository-level Apple secrets, and remove this
repository from any organization secrets that supplied those names. Then revoke the legacy App Store Connect key and the old Apple Development
certificate. Repository and organization secrets are captured when a run is queued, and
deleting a GitHub secret does not invalidate a key or certificate already copied out. The
workflow intentionally does not fall back to the old names.

## Enable Apple Weather on the iPhone App ID

Before signing a build with WeatherKit, open **Certificates, Identifiers & Profiles**
→ **Identifiers**, select the iPhone App ID, enable **WeatherKit** in both **App
Capabilities** and **App Services**, then save. Xcode's automatic signing can refresh
the provisioning profile with the new entitlement. This is a one-time step for each
iPhone App ID. [Apple Developer instructions](https://developer.apple.com/help/account/identifiers/enable-app-capabilities/#Enable-WeatherKit)

## Building locally

The same script runs on a Mac. After `tuist install && tuist generate --no-open` in
`apps/apple`:

```sh
APPLE_TEAM_ID=… APP_STORE_CONNECT_KEY_ID=… APP_STORE_CONNECT_ISSUER_ID=… \
APP_STORE_CONNECT_KEY_PATH=~/.appstoreconnect/private_keys/AuthKey_….p8 \
BUILD_NUMBER="$(date -u +%Y%m%d).$((10#$(date -u +%H%M%S)))" UPLOAD=0 scripts/testflight
```

`UPLOAD=0` exports a signed `.ipa` without uploading. Leave it out to upload, and use a
build number higher than any already in App Store Connect. Set `MARKETING_VERSION` to
override the version from the xcconfig.
