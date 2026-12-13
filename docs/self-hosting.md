# Building your own copy

MadeGood has no server to host (docs/PLAN.md, #336): recordings, analysis and history
stay on the user's devices, and the only web presence is the static site in `site/`
([site.md](site.md)). Running your own copy means building the apps under your own
bundle IDs and, if you want, serving your own copy of the site.

Placeholders below: `<prefix>` is your reverse-DNS bundle prefix (for example
`com.example.madegood`). Never commit real team IDs, account IDs or secrets (AGENTS.md).

## Apple setup

Needs an Apple Developer Program membership.

1. **App IDs.** In Certificates, Identifiers & Profiles, register explicit App IDs for
   `<prefix>`, `<prefix>.watchkitapp`, `<prefix>.widgets` and
   `<prefix>.watchkitapp.complications`. Enable HealthKit on the first two and
   WeatherKit on `<prefix>` ([releasing.md](releasing.md#enable-apple-weather-on-the-iphone-app-id)).
2. **iCloud sync.** On `<prefix>`, enable iCloud with CloudKit and Push Notifications,
   create the container `iCloud.<prefix>` and assign it to the App ID. Before the first
   TestFlight or App Store build, deploy the development schema (`SealedRecord`,
   `KeyCheck`) to production in the CloudKit console ([device-sync.md](device-sync.md)).
3. Nothing else: the apps have no accounts, so there is no Sign in with Apple, Services
   ID or server key to set up.

## The apps

Copy `apps/apple/Config/Local.xcconfig.example` to `Local.xcconfig` (gitignored) and
set:

```
DEVELOPMENT_TEAM = <your team ID>
BUNDLE_ID_PREFIX = <prefix>
MADEGOOD_SITE_URL = https:/$()/<your site>
```

`$()` stops xcconfig reading `//` as a comment. `MADEGOOD_SITE_URL` is where
Settings → About → Privacy Policy points (`<site>/privacy`); leave it out to keep
madegood.app.

Then `mise install`, and in `apps/apple`: `tuist install && tuist generate`.

**TestFlight.** [releasing.md](releasing.md) covers the workflow, secrets and App Store
Connect setup. A fork also needs `BUNDLE_ID_PREFIX` in `Local.xcconfig` or passed to
`scripts/testflight` as a build setting.

## Weather

The iPhone calls Apple WeatherKit directly (`App/Sources/Weather/`), for local
conditions and the sailing wind comparison, with the App ID's WeatherKit capability; no
server key is involved. Each request sends a fixed 0.1° × 0.1° grid cell (about 11 km
per side at the equator) instead of the exact position, and the answers stay in a
purgeable cache on the iPhone. See [metrics.md](metrics.md) for how wind is used.

## The website

See [site.md](site.md): the site is plain files in `site/public/`, deployed as an
assets-only Cloudflare Worker, but any static host can serve a fork's copy.
