# Roadmap

The state of each [PLAN.md](PLAN.md) phase: what has merged (by pull request) and what
is left. Each "Left" row has a GitHub issue. Status comes from reading `main`;
real-world checks (battery, on-water accuracy, TestFlight sessions, behavior on a
physical watch or iPhone) are marked **unverified**, because the repository cannot show
them.

Legend: ✅ done · 🟡 partly done · ⬜ not started

## Summary

The code for Phases 0–3 is merged, and 1.0.0 is scoped for the App Store (Phase 4):
session sharing is switched off for now (#202) and Voyages are hidden in Release (#138).
Before 1.0.0, a design overhaul (iPhone #172–#185, web #234–#239), design-review fixes
(#225, #229, #232) and a metric accuracy pass (#219, #221, #223, #224, #226–#228, #231)
merged.

What stands between the phases and their exit criteria is real-world verification and
App Store work, which only the owner can do:

1. Record real paddles and sails, anonymize and label them (the labeling tool is in
   #177), and publish them to the fixture bucket (fixtures/README.md). The Phase 0 and
   Phase 2 exit criteria need them. The fixture manifest is still empty.
2. Ten TestFlight sessions and a 3-hour watch battery run (Phase 1).
3. Watch → iPhone handoff on physical devices. Simulators drop WatchConnectivity file
   transfers, so the handoff cannot be checked there. Transfers were reworked in
   #165–#170, #176 and #222 and still need a device check.
4. The anchor alarm on a locked physical iPhone over several hours.
5. The end-to-end check on production: sign in on both sides, a watch session on the
   web within a minute, privacy zones (Phase 3).
6. App Store submission: a public TestFlight link, the App Store Connect listing and
   the remaining items in docs/app-store.md (Phase 4).

Next for the sports already in the app: the [sport additions](#sport-additions). The
first wave has merged: spoken cues, back to launch, paddling targets and windsurf run
callouts. So have the turnaround alert, personal records and the sailing windward mark.

## Phase 0: Foundations

| Task | Status | Pull requests |
|---|---|---|
| 1. Repo hygiene, policies, templates, DCO | ✅ | #2, #11, #14 |
| 2. Tooling: pnpm, Biome, Tuist, `Local.xcconfig.example` | ✅ | #3 |
| 3. WaterKit skeleton, track v1 codec, raw reader | ✅ | #4 |
| 4. Raw recorder app (watch + phone, NDJSON, transfer, share) | ✅ | #6; raw format 2: #87, #91; smaller files: #169; format 3 (motion as arrays): #175; 50 Hz motion: #178; format 4 (monotonic times, transfer manifest): #222 |
| 5. `waterkit-replay` CLI | ✅ | #7 |
| 6. Web skeleton (Worker, D1, R2, preview deploy) | ✅ | #9, #33; shared staging previews and credential boundaries: #209 |
| 7. CI (WaterKit Linux, Apple build, web) | ✅ | #3, #5, #10, #29, #47, #48, #89; iPhone unit tests on pull requests: #199 |
| 8. `scripts/anonymize-track` and fixtures layout | ✅ | #8; stroke labeling and scoring (`scripts/label-strokes`): #177 |

Fixture hosting is decided (PLAN §10): a public R2 bucket with checksums pinned in Git,
`scripts/fetch-fixtures`, and accuracy tests over every labeled fixture (#99).

**Left**

- ⬜ **Exit criterion:** record a real paddle and a real sail and open them in
  `waterkit-replay` (#106). **Unverified**: the only committed fixture is synthetic.
- ⬜ Create the public fixture bucket and publish the first labeled recordings
  (#107, fixtures/README.md). `scripts/fixture-manifest.json` is empty.

## Phase 1: MVP tracker

| Task | Status | Pull requests |
|---|---|---|
| 1. Session engine: GPS cleaning, auto-pause, laps | ✅ | #23; shared GPS-engine fixes (jitter, gaps, bad Doppler, pre-start fixes): #223 |
| 2. Watch session UI (start, metrics, map, controls, summary) | ✅ | #25, #27, #39, #42; polish and wet-hands confirmations: #186, #190; design review: #229 |
| 3. iPhone mirrored live view, standalone sessions, Live Activity | ✅ | #26, #30, #45, #52; live view styling: #183 |
| 4. Storage and watch → phone handoff | ✅ | #6, #31 (track files on disk; SwiftData dropped, #74); reliable transfers: #165, #166, #167, #170, #176, #222 |
| 5. HealthKit save (workout, route, HR) | ✅ | #28; pauses and workout ownership: #220 |
| 6. iPhone history and session detail | ✅ | #26, #49, #50, #51, #88; overhaul: #172, #174, #179, #181, #182, #185; Recently Deleted: #189, #191, #198, #218; statistics: #180; design review: #232 |
| 7. GPX export, units settings | ✅ | #24, #39; stored metrics match replay and GPX: #219 |
| 8. TestFlight pipeline | ✅ | #35, #46, #73, #94; `MADEGOOD_API_URL` configured (#109); version 1.0.0: #203 |

Also merged: watch complication (#32), appearance setting (#43), sport icons and rows
(#41, #44), start countdown keep-awake (#40), 32-bit watch recording fix (#68), start
screen reordering and conditions (#75, #90; pull-to-refresh waits for the fetch: #155),
brand and app icon (#83), one confirmation card instead of system dialogs (#200).

**Left**

- ⬜ **Exit criterion:** 10 real sessions on TestFlight with no crashes or data loss,
  and a 3-hour watch session at ≤ 20 %/h battery (#108). **Unverified.**
- ⬜ Watch → iPhone handoff on physical devices (#110). **Unverified**: simulators
  report file transfers as finished but never deliver them.

## Phase 2: Sport intelligence

| Task | Status | Pull requests |
|---|---|---|
| 1. Paddling stroke detection and sport page | ✅ | #59; stroke-based intervals: #102; moving-time strokes and vehicle legs: #168, #173; rhythm counting, portages, swell gate: #228; 50 Hz: #178 |
| 2. Sailing maneuvers, wind estimate (+ Apple Weather), VMG, sport page | ✅ | #54, #67; Apple WeatherKit: #137, #141; wind axis, shifts, light air, dead-run gybes: #226; flat live cost: #231 |
| 3. Race countdown and start line | ✅ | countdown: #39, #40; start line: #77; persisted results, symmetric OCS uncertainty: #221 |
| 4. Windsurf speed categories and speed page | ✅ | #57; planing time and gybes: #100; runs, alphas and speed windows by definition: #224 |
| 5. Motorboat profile: nm log, fuel estimate, anchor alarm | ✅ | #60; anchor alarm: #101, #150; MOB pin, anchor coverage, fuel without speed: #227 |
| 6. Man-overboard on watch and phone | ✅ | watch and Action button: #27, #58; iPhone: #81, #134 |
| 7. Post-session screens (maneuver list, stroke charts, speed bests) | ✅ | #50, #54, #57, #59, #67 |
| 8. `docs/metrics.md` | ✅ | with each metric PR, completed in #70 |

Also merged: heart-rate zones for every sport (#97).

**Left**

- ⬜ **Exit criterion:** every metric meets its accuracy target on a labeled fixture
  set in CI (#111). The harness (#99) and labeling tool (#177) are in place; it needs
  labeled real paddling and sailing recordings.
- ⬜ Anchor alarm on a locked physical iPhone (#112): alarm delivery and Stop, several
  hours in the background, battery, permission and clock changes. **Unverified.** Known
  limits, documented in #101 and #150: drift alarms more than 5 m outside the swing
  radius with good GPS, and AlarmKit has no atomic cancel.
- ⬜ Windsurf planing and gybe accuracy on real recordings (#114). **Unverified.**

## Phase 3: Cloudflare backend and website

| Task | Status | Pull requests |
|---|---|---|
| 1. D1 schema, Drizzle, OpenAPI, Swift client codegen | ✅ | #34, #37 |
| 2. Sign in with Apple (iOS + web), tokens, account deletion, data export | ✅ | #36, #63, #76; deletion: #78, #135; export: #79 |
| 3. iPhone sync: background upload queue, retries, status | ✅ | #65; deletes while queued: #196, #197 |
| 4. Upload endpoints, R2, queue consumer (bounds, fix times) | ✅ | #37; consumer: #72; long sessions: #222 |
| 5. Web dashboard, session page, profile, settings | ✅ | #63, #64, #86; profile `/u/:handle`: #95, #149, #152; Night Water overhaul: #234, #236, #237, #238, #239; route previews (migration 0019): #235; MapLibre 6: #214 |
| 6. Visibility, privacy zones, Open Graph | ✅ | #64; route images: #96; sharing switch and shared-sessions list: #154. **Sharing is off** in production (#202, migration 0018): every session is private, and the `SHARING` var turns it back on |

Also merged: settings sync between devices (#62), rate limits on auth and uploads (#98),
one public address at madegood.app (#85), Cloudflare IDs from secrets (#84), shared-session
WeatherKit wind (#140), redacted Worker diagnostics (#135), web launch fixes (#225).

**Left**

- ⬜ **Exit criterion:** sign in on both sides, a watch session on the web within a
  minute, privacy zones verified (#115). **Unverified** on production. Shared-link
  previews wait until sharing returns.
- ⬜ Measure route-image CPU on a deployed preview (#116). Images render on a cache miss
  (capped input), and simultaneous misses each render (#96). Only shared sessions use
  them, so this can wait until sharing returns.
- ⬜ Check the rate limits against real Cloudflare behavior (#117).

## Phase 4: Public launch (Sessions)

| Task | Status | Pull requests |
|---|---|---|
| Landing page & support | ✅ | #69; runtime `DOWNLOAD_URL`: #105; `/support`: #136; Night Water pages: #239 |
| Docs: self-hosting, metrics, App Store review materials | ✅ | #70, #133 |
| Roadmap for contributors | ✅ | this file; issues created (#106–#132) |
| Account deletion in the app and on the web | ✅ | #78, #135 |
| Privacy policy, privacy manifests, purpose strings | ✅ | #82, #93, #133, #135, #149; sharing-off update: #202; dated 5 December 2026: #245 |
| App Store screenshots & Release scoping | ✅ | Voyages hidden in Release (#138); repeatable iPhone + Watch screenshots (#139, #204); sharing off (#202); version 1.0.0 (#203) |

**Left** (details in docs/app-store.md, "Open items")

- ⬜ Public TestFlight link (#119), then set `DOWNLOAD_URL` once 1.0.0 is on sale
  (runtime config shipped in #105; app-store.md item 18).
- ⬜ App Store Connect listing, nutrition label, review notes, submission (owner; #120).
  Remaining app-store.md items: 14 (screen recording of a real session), 15 (Cloudflare
  production settings), 16 (WeatherKit secrets), 18 (`DOWNLOAD_URL`).
- ⬜ Finish the App Store Connect and signing-credential rotation and name a release
  reviewer (left open in #209).

## Sport additions

New functionality for the sports already in the app (kayak, canoe, SUP, sailing,
windsurf and wing, motorboat), alongside Phases 5 and 6. Each row has an issue labeled
`sport-additions`. Live cues are haptics today; spoken cues (#247) give them a voice,
and the later cues build on it. Anything shown as a bearing or route is labeled "not
for navigation". Each feature documents its rules in docs/metrics.md.

**First wave** (merged): #247, #248 (display only), #250 and #260. The turnaround alert
split from #248 into #273: it needs a time-home estimate that errs early and real
recordings to calibrate it.

**Second wave** (merged): the turnaround alert (#300), personal records (#304) and the
windward mark (#306). Records and the windward mark alert on the watch only; the
windward mark's laylines last a fixed 5 minutes after the sailor sets the wind.

| Sport | Addition | Status | Issue |
|---|---|---|---|
| All | Spoken cues for laps, distance alerts and a timed summary (AirPods or speaker) | ✅ #267 | #247 |
| All | Back to launch: bearing, distance and time home | ✅ #268 | #248 |
| All | Turnaround alert: turn back in time to reach launch | 🟡 #300; calibration: #289 | #273 |
| All | Personal records across sessions, with a new-record alert | ✅ #304 | #249 |
| Paddling | Stroke-rate and pace target ranges with out-of-range haptics | ✅ #269 | #250 |
| Paddling | Interval workouts (work / rest repeats) on top of the target ranges | ⬜ | #251 |
| Canoe, SUP | Switch-sides reminder and side balance | ⬜ | #252 |
| Paddling | Wind and current effect by heading, outbound vs return | ⬜ | #253 |
| Paddling | Watch wrist and paddling style setting or short calibration | ⬜ | #254 |
| Sailing | Windward mark, laylines and VMG to the mark | ✅ #306 | #255 |
| Sailing | Distance lost per tack and gybe, and recovery time | ⬜ | #256 |
| Sailing | Start review: distance and speed at the gun, time to cross, OCS | ⬜ | #257 |
| Sailing | Live lift and header against the mean wind | ⬜ | #258 |
| Sailing | Target speeds from your own sessions (GPS-only polar) | ⬜ | #259 |
| Windsurf | Spoken and haptic run callouts | ✅ #270 | #260 |
| Windsurf | Alpha 500 helper | ⬜ | #261 |
| Wing | Time on foil | ⬜ | #262 |
| Motorboat | Fuel range and a low-fuel warning | ⬜ | #263 |
| Motorboat | Speed limit alert | ⬜ | #264 |
| Motorboat | Engine hours and service reminders | ⬜ | #265 |

Suggested order now: calibrate the turnaround alert (#289) once real recordings exist,
then the rest by sport. The accuracy
checks with real recordings (Phases 0 and 2) still matter most for #250, #256, #260 and
#273, which rely on stroke, maneuver, run and speed numbers.

## Phase 5: Voyages

| Task | Status | Pull requests |
|---|---|---|
| 1. Voyage/leg models, multi-day recording, auto departure/arrival | 🟡 | offline leg recording with recovery: #53. Adaptive sampling policy and departure/arrival detector in WaterKit (docs/voyage-recording.md): #217. Voyages are hidden in Release builds until Phase 5 ships (#138) |
| 2. Log entry UI, hourly entries, barometer, stats, PDF/CSV | 🟡 | typed and spoken log entries, behind the Voyages flag: #310 |
| 3. Voyages sync, D1 tables, web voyage page | 🟡 | private sync of completed legs, local opt-in only: #55 (docs/private-voyage-sync.md) |
| 4. Routes and waypoints, navigation data, OpenSeaMap, offline regions | ⬜ | |
| 5. Live sharing (positions, Durable Object, live page, delay, backfill) | 🟡 | loopback-only prototype: #56 (docs/voyage-sharing.md, docs/local-voyage-transport.md); live links unregistered while sharing is off (#202) |
| 6. Watch companion | ⬜ | |

**Left**

- 🟡 Adaptive sampling and low-power moored mode; auto departure and arrival (#121).
  The WaterKit policy and state machine are done (#217). Wiring them into the iPhone
  recorder, with device checks, is open in #216.
- ⬜ Log entries (one-tap, hourly automatic, barometer), voyage stats, PDF/CSV export
  (#122).
- ⬜ Turn on private voyage sync in production (now behind `VOYAGE_PRIVATE_LOCAL`),
  and the `/v/:slug` web voyage page (#123).
- ⬜ Routes and waypoints on phone and web, GPX routes, XTE/ETA, OpenSeaMap overlay
  labeled "not for navigation", offline regions (#124).
- ⬜ Live sharing beyond loopback (now behind `VOYAGE_LIVE_LOCAL`): share delay,
  home-port hiding, offshore queue and backfill, Durable Object migrations on preview
  (#125). It also needs sharing back on (#202).
- ⬜ Watch companion: voyage glance, next waypoint, MOB, quick log entry (#126).
- ⬜ **Exit criterion:** overnight passage at ≤ 25 % battery per 24 h, followed live
  ashore, a route followed with correct XTE/ETA (#127).

## Phase 6: Boat instruments

Not started.

- ⬜ NMEA 0183 (TCP/UDP) and Signal K clients, connection UI, Local Network permission
  (#128).
- ⬜ WaterKit NMEA parser with recorded fixture logs (#129).
- ⬜ True wind, depth log, engine hours, measured polars (#130).
- ⬜ Instrument wind in sailing metrics (#131).
- ⬜ **Exit criterion:** two gateway brands or a Signal K server; true wind within ±5°
  (#132).

## Open bugs and follow-ups

Outside the phase plan, open on `main`:

- #244: stroke detection is slower after #178, and History waits on every session
  (#243 builds WaterKit optimized in Debug as a stopgap).
- #230: a manual pause can overtake a GPS fix still on its way to the recorder.
- #242: flaky `ManOverboardTests` unit test.
- #271: live and replay disagree on a fix stamped before a manual pause that arrives
  after it.
- #272: spoken cues activate the audio session on the main thread.
- #274: the macOS WaterKit tests hit their 20-minute timeout on every push to `main`.
- #275: flaky iPhone Sync UI tests on `main` (an app crash, or a test with no result).
- #240: sharing-on wording and demo-library sync gaps (self-hosted `SHARING=on`, Debug
  demo flags).

## Later

From PLAN §8: segments and leaderboards, clubs and regattas, tides and currents,
weather routing, AIS, iPad layout, more sports. Interval workouts with audio cues moved
to the sport additions (#247, #251).
