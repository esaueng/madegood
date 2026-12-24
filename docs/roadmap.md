# Roadmap

The state of each [PLAN.md](PLAN.md) phase: what has merged (by pull request) and what
is left. Each "Left" row has a GitHub issue. Status comes from reading `main`;
real-world checks (battery, on-water accuracy, TestFlight sessions, behavior on a
physical watch or iPhone) are marked **unverified**, because the repository cannot show
them.

Legend: ✅ done · 🟡 partly done · ⬜ not started

## Summary

The code for Phases 0–3 and 5 is merged. TestFlight is at 1.2.1; nothing is on the App
Store yet (Phase 4). The first App Store release was scoped without Voyages (#138), but
Release builds have had them since TestFlight 1.1 (#416), so whether it includes them is
open again. Phase 3 changed (#336): MadeGood dropped its Cloudflare
backend and web app for on-device storage, and end-to-end encrypted sync between the
user's own devices merged in five parts (#337–#340, #342). It ships in Release builds.
Along the way, a design overhaul (iPhone #172–#185), design-review fixes (#225, #229,
#232), a metric accuracy pass (#219, #221, #223, #224, #226–#228, #231), a recording and
Record screen refresh (#325, #328, #331–#333, #335) and a website redesign (#363–#366)
merged.

Since then the work has been on the watch and on releasing it: TestFlight takes its version
from what merged (#412) and refuses to upload unless the Watch UI tests passed for the same
code (#419, #427); a crash when the iPhone answered a message is fixed (#420); a session
goes on after a crash or relaunch, on the watch (#421) and on the iPhone (#423); and a freeze
opening Alerts and cues or the voyage log is fixed (#430). Those app fixes are
**unverified** on physical devices.

What stands between the phases and their exit criteria is real-world verification and
App Store work, which only the owner can do. In this order, because one real outing on the
current TestFlight build covers part of the first three:

1. Record real paddles and sails (#106), anonymize and label them (the labeling tool is in
   #177), and publish them to the fixture bucket (#107, fixtures/README.md). The Phase 0 and
   Phase 2 exit criteria need them. The fixture manifest is still empty.
2. Ten TestFlight sessions and a 3-hour watch battery run (Phase 1, #108).
3. Watch → iPhone handoff on physical devices (#110). Simulators drop WatchConnectivity
   file transfers, so the handoff cannot be checked there. Transfers were reworked in
   #165–#170, #176 and #222 and still need a device check.
4. The anchor alarm on a locked physical iPhone over several hours (#112).
5. Device sync's exit check on real devices (Phase 3, #115): a watch session on a
   second iPhone or iPad within a minute, over iCloud and nearby. TestFlight builds use
   the CloudKit production environment, so confirm the schema is deployed there first.
6. Decide whether the first App Store release has Voyages. With them, the listing, review
   notes and screenshots must describe them; without them, hide them in Release again
   (docs/app-store.md, item 12).
7. App Store submission: the export compliance answer for sync's encryption (#369), the
   credential rotation (#370), a public TestFlight link (#119), the App Store Connect
   listing (#120) and the remaining items in docs/app-store.md (Phase 4).

Next for the sports already in the app: the [sport additions](#sport-additions). The
first wave has merged: spoken cues, back to launch, paddling targets and windsurf run
callouts. So have the turnaround alert, personal records and the sailing windward mark.
Voyage navigation (Phase 5 task 4) has merged behind the Voyages flag: routes, following a
route, route sync, offline NOAA charts and the watch glance (#376–#381, #386). Its device
checks are in docs/voyage-navigation.md. So have legs that start and end by themselves,
with low-power location between them (#216), and one-tap and hourly log entries with
the iPhone barometer (#393), voyage stats (#394), PDF, CSV and GPX export (#122), and
voyages, finished legs and log entries through device sync (#123).
The watch companion (#126) has merged too (#399–#401), so Phase 5's code is done; its
device checks remain, and TestFlight builds have Voyages since 1.1 so they can be done on
the water (docs/releasing.md, "Voyages"). Phase 6 started with instrument parsing and log anonymizing (#403,
#404) and the iPhone's connection and dashboard readings (#405, #407), which are behind
the Voyages flag, and is paused for now.

Next in code: the open bugs below. New sport additions wait for real recordings to check
them against.

## Phase 0: Foundations

| Task | Status | Pull requests |
|---|---|---|
| 1. Repo hygiene, policies, templates, DCO | ✅ | #2, #11, #14 |
| 2. Tooling: pnpm, Biome, Tuist, `Local.xcconfig.example` | ✅ | #3 |
| 3. WaterKit skeleton, track v1 codec, raw reader | ✅ | #4 |
| 4. Raw recorder app (watch + phone, NDJSON, transfer, share) | ✅ | #6; raw format 2: #87, #91; smaller files: #169; format 3 (motion as arrays): #175; 50 Hz motion: #178; format 4 (monotonic times, transfer manifest): #222 |
| 5. `waterkit-replay` CLI | ✅ | #7 |
| 6. Web skeleton (Worker, D1, R2, preview deploy) | ✅ | #9, #33; shared staging previews and credential boundaries: #209; replaced by the static site in Phase 3 task 1 |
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
| 8. TestFlight pipeline | ✅ | #35, #46, #73, #94; `MADEGOOD_API_URL` configured (#109); version 1.0.0: #203; version from the merged pull requests: #412; Watch UI tests required before an upload: #419, #427 |

Also merged: watch complication (#32), appearance setting (#43), sport icons and rows
(#41, #44), start countdown keep-awake (#40), 32-bit watch recording fix (#68), start
screen reordering and conditions (#75, #90; pull-to-refresh waits for the fetch: #155),
brand and app icon (#83), one confirmation card instead of system dialogs (#200), going
on with a session after a crash or relaunch, on the watch (#421) and on the iPhone (#423).

**Left**

- ⬜ **Exit criterion:** 10 real sessions on TestFlight with no crashes or data loss,
  and a 3-hour watch session at ≤ 20 %/h battery (#108). **Unverified.**
- ⬜ An iPhone-only session after a crash, on the water with a physical iPhone (#423).
  **Unverified**: only simulators, never locked, have shown it. Record with the phone locked
  in a dry bag and make the app crash. Check that iOS relaunches it by itself, that the same
  session goes on with the Live Activity's timer unchanged, and that positions arrive before
  the phone is unlocked; if not, the session must say "Waiting for GPS" or "Open MadeGood for
  GPS". Then swipe the app away in the app switcher during a session and open it again. In the
  simulator HealthKit keeps the workout and the session goes on; Apple does not say what an
  iPhone does. If the workout has ended, the recording must be in History as it was. Last,
  restart the iPhone during a session, wait a few minutes before unlocking it, and open the app:
  the session must go on or be in History, whichever way iOS launched the app.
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

## Phase 3: Device sync (#336)

The Cloudflare backend and website first built here (#34–#239: D1, R2 and queues, the
OpenAPI client, Sign in with Apple, uploads, the web dashboard, sharing and privacy
zones) were removed in favor of on-device storage and end-to-end encrypted sync between
the user's own devices (PLAN §7). Settings sync between watch and iPhone (#62) stays.

| Task | Status | Pull requests |
|---|---|---|
| 1. Remove the Worker, API, OpenAPI client, accounts and uploads; static landing, privacy and support pages | ✅ | plan: #337; removal and static site: #339; madegood.app moved to the static site and the old backend retired on 2026-12-13: #357; site redesign: #363–#366 |
| 2. Sync core: records, stamps and merge, sealed envelope, opaque names, key handling | ✅ | `packages/SyncKit`: #338 |
| 3. iCloud transport: CloudKit zone, change tokens, subscriptions, key in iCloud Keychain | ✅ | #340 |
| 4. Nearby transport: Bonjour + TLS-PSK, QR pairing with fingerprints | ✅ | #342 |
| 5. Settings and status UI, privacy policy and App Store privacy answers | ✅ | Settings sync section: #340; `/privacy` sync section: #339, #342; Local Network and camera strings: #342 |

**Left**

- ⬜ **Exit criterion:** a session recorded on the watch appears on a second iPhone or
  iPad on the same iCloud account within a minute, and on a nearby device with iCloud
  off; the CloudKit dashboard shows only opaque names and ciphertext (#115).
  **Unverified**: CloudKit and Bonjour need signed builds on real devices
  (docs/device-sync.md, "Trying it with real iCloud" and "Trying nearby sync on two
  iPhones").
- ⬜ Confirm the CloudKit schema is deployed to the production environment, which the
  TestFlight builds use (docs/device-sync.md; owner, in the CloudKit console).
  **Unverified**: the repository cannot show it.
- ⬜ Rare edge cases the merges left open: iCloud (#341), nearby (#344) and after a crash
  (#433). An older version replacing a newer one after a crash (#397) is fixed (#432).

## Phase 4: Public launch (Sessions)

| Task | Status | Pull requests |
|---|---|---|
| Landing page & support | ✅ | #69, #136, #239; static pages in `site/` since Phase 3 task 1 |
| Docs: own builds, metrics, App Store review materials | ✅ | #70, #133 |
| Roadmap for contributors | ✅ | this file; issues created (#106–#132) |
| Privacy policy, privacy manifests, purpose strings | ✅ | #82, #93, #133, #135, #149; rewritten for on-device storage in Phase 3 task 1 |
| App Store screenshots & Release scoping | 🟡 | Voyages hidden in Release (#138), then included again since TestFlight 1.1 (#416), so the scope is to decide; repeatable iPhone + Watch screenshots (#139, #204); sharing off (#202); version 1.0.0 (#203) |

**Left** (details in docs/app-store.md, "Open items")

- ⬜ Decide whether the first App Store release has Voyages (owner; app-store.md item 12).
- ⬜ Public TestFlight link (#119), then add the App Store link to `site/public/index.html`
  once the first release is on sale (app-store.md item 18).
- ⬜ App Store Connect listing, nutrition label, review notes, submission (owner; #120).
  Remaining app-store.md items: 14 (screen recording of a real session), 18 (the App
  Store link).
- ⬜ Export compliance: `ITSAppUsesNonExemptEncryption` is still `false`, but sync seals
  records with AES-GCM and nearby sync uses TLS 1.2 with a pre-shared key (owner
  decision, #369, app-store.md item 19).
- ⬜ The listing description and review notes leave out device sync, which the
  build has (app-store.md item 20).
- ⬜ Finish the App Store Connect and signing-credential rotation and name a release
  reviewer (#370, left open in #209).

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

Suggested order now: none until real recordings exist. Then calibrate the turnaround alert
(#289), and the rest by sport. The accuracy
checks with real recordings (Phases 0 and 2) still matter most for #250, #256, #260 and
#273, which rely on stroke, maneuver, run and speed numbers.

## Phase 5: Voyages

| Task | Status | Pull requests |
|---|---|---|
| 1. Voyage/leg models, multi-day recording, auto departure/arrival | 🟡 | offline leg recording with recovery: #53. Adaptive sampling policy and departure/arrival detector in WaterKit (docs/voyage-recording.md): #217. Legs that start and end by themselves, low-power moored mode, in the iPhone recorder: #216 (device checks open). Voyages were hidden in Release for 1.0 (#138) and are in TestFlight builds since 1.1 for the device checks |
| 2. Log entry UI, hourly entries, barometer, stats, PDF/CSV | ✅ | typed and spoken log entries, behind the Voyages flag: #310. One-tap and hourly entries with the iPhone barometer: #393. Voyage stats: #394. Log as PDF and CSV, track as GPX: #122 |
| 3. Voyages through device sync (voyage, log and leg-journal records) | ✅ | the server-based private voyage sync (#55) was removed in Phase 3 task 1; device sync for sessions: #338, #340, #342. Voyages, finished legs and log entries: #123 (#397 fixed in #432; follow-ups #398, #433) |
| 4. Routes and waypoints, navigation data, charts, offline regions | ✅ | planned in [voyage-navigation.md](voyage-navigation.md) (six tasks, tracked in #124). WaterKit route models, GPX routes, `RouteFollower` and magnetic declination: #376. iPhone route library, planner and GPX import/export: #377. Following a route (dashboard, alarms, Live Activity, true or magnetic): #378. Route and waypoint sync: #379, with orphaned waypoints and edits cut short by a crash: #386. Offline NOAA chart regions: #380. Next-waypoint glance and route alarms on the watch: #381. Device checks are listed in voyage-navigation.md, "Still to verify"; on-device ENC rendering: #387 |
| 5. Watch companion | ✅ | next-waypoint glance and route alarms: #381. Voyage glance (leg time and distance, SOG and COG, latest entry), one-tap log entries and man overboard during a voyage from the watch: #126 |

Live position sharing for people ashore is out of scope (PLAN §1, #336); its loopback
prototype (#56) was removed in Phase 3 task 1, and its issue (#125) is closed. A voyage
is shared as a file.

**Left**

- 🟡 Adaptive sampling and low-power moored mode; auto departure and arrival (#121).
  The WaterKit policy and state machine (#217) and the iPhone recorder's wiring (#216)
  are done. Left: the device checks in #216 (a night at anchor without a false
  departure, a real departure and arrival, battery).
- ✅ Log entries (one-tap, hourly automatic, barometer), voyage stats, PDF/CSV export
  (#122). Not covered: wind from instruments or Apple Weather (instruments are Phase 6,
  #128–#131), and photo entries.
- ✅ Voyages, finished legs and log entries through device sync (#123). A leg syncs once
  it ends; deleting a voyage or leg isn't possible yet, so neither syncs.
- ✅ Routes and waypoints on the phone, GPX routes, XTE/VMC/ETA and alarms, NOAA chart
  tiles with offline regions, labeled "not for navigation" (#124,
  docs/voyage-navigation.md). Left: the device checks in that document's "Still to
  verify", and current ENCs on the device (#387).
- ✅ Watch companion (#126): the next-waypoint glance and route alarms (#381), the
  voyage glance, one-tap log entries and man overboard during a voyage. Left: checks
  between a real iPhone and watch.
- ⬜ **Exit criterion:** overnight passage at ≤ 25 % battery per 24 h, synced to a second
  device, a route followed with correct XTE/ETA (#127).

## Phase 6: Boat instruments

Paused: what has merged is in builds with Voyages (Voyages > Instruments, off until set up); network discovery of Signal K servers,
#130 and #131 wait until the work resumes.

- 🟡 NMEA 0183 (TCP/UDP) and Signal K clients, connection UI, Local Network permission
  (#128): Voyages > Instruments connects and shows live readings, and the route dashboard
  and active voyage show wind, depth, boat speed, heading and water temperature
  (docs/instruments.md). Left: finding gateways and Signal K servers on the network.
- 🟡 WaterKit NMEA parser with recorded fixture logs (#129): NMEA 0183 and Signal K
  parsing into SI readings, tested on synthetic logs, and an anonymizer and check for
  instrument logs (docs/instruments.md). Left: logs recorded on real boats.
- ⬜ True wind, depth log, engine hours, measured polars (#130).
- ⬜ Instrument wind in sailing metrics (#131).
- ⬜ **Exit criterion:** two gateway brands or a Signal K server; true wind within ±5°
  (#132).

## Open bugs and follow-ups

Outside the phase plan, open on `main`:

- Rare cases in sync: #341, #344, #375, #433, and #398, to fix before voyages can be
  renamed.
- #402: a man-overboard mark from the watch can be lost if iOS ends the iPhone app
  mid-update (#401 follow-up).
- #230: a manual pause can overtake a GPS fix still on its way to the recorder.
- #242: flaky `ManOverboardTests` unit test.
- #271: live and replay disagree on a fix stamped before a manual pause that arrives
  after it.
- #272: spoken cues activate the audio session on the main thread.
- #275: the Voyages availability UI test crashed the app once; not yet reproduced.
- #320 and #321: iPhone UI tests that fail intermittently or at the test level. Since
  #367 the simulator UI suites run only from Actions > CI > Run workflow. #415 collects
  the flaky ones, on the watch too.
- #424: a TestFlight upload can't record its version if main's workflows change while it
  runs, so don't merge during an upload. #426: GitHub sometimes loses the Mac during the
  Watch UI tests, and they must be run again.
- #311, #314: Logbook period editor and "ask your logbook" follow-ups; #299: cold
  Siri totals can hit the intent time limit.

Closed as obsolete with the backend's removal (#336): #116, #117, #125, #240, #303, #305
and #327. #115, #123 and #127 were rewritten for device sync, and #275 was narrowed to
its Voyages test crash.

## Later

From PLAN §8: segments and leaderboards, clubs and regattas, tides and currents,
weather routing, AIS, iPad layout, more sports. Interval workouts with audio cues moved
to the sport additions (#247, #251).
