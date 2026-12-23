# Build Plan

An open-source (Apache 2.0) app for time on the water: iPhone + Apple Watch apps, with
everything kept on the user's own devices. Two modes share one tracking engine:

- **Sessions** (watch-first): workout-style tracking for sailing, windsurfing,
  motorboating, kayak, canoe, and SUP, with sport-specific metrics.
- **Voyages** (iPhone-first, sailing-focused): passage logging over hours or days,
  planned routes and waypoints, live position sharing, and boat instrument data (NMEA).

Sessions ship first (Phases 0–4); Voyages build on the same engine, storage, and
device sync (Phases 5–6).

**On-device decision (#336).** MadeGood runs no backend. Recordings, analysis and
history live on the user's devices; there are no MadeGood accounts, no API and no web
app. A user's own devices sync with each other end-to-end encrypted (§7): through their
private iCloud database, where Apple stores only ciphertext, or directly between nearby
devices. madegood.app is a static site (landing, privacy policy, support) with no
server code. This replaces the Cloudflare backend and website of Phase 3.

Name: **MadeGood** · domain **madegood.app** · App Store name
"MadeGood: Sail & Kayak Tracker" (the App Store caps names at 30 characters) ·
bundle prefix `app.madegood` (forks override it in `Local.xcconfig`) · GitHub repo
`esaueng/madegood` (the Esau Engineering organization).

---

## 1. Goals and non-goals

**Goals (v1)**

- Sports: sailing, windsurfing (incl. wing/kite later), motorboating, kayak, canoe, SUP.
- Start/stop from Apple Watch or iPhone; either device can run a session alone.
- Sport-specific metrics: tacks/gybes, VMG, speedsurfing categories, stroke rate,
  distance per stroke, anchor alarm, man-overboard.
- On-device: works offline with no account. Nothing leaves the user's devices except
  what they share themselves (GPX, images, raw recordings) and their own end-to-end
  encrypted sync.
- Sync between the user's own devices, end-to-end encrypted, through iCloud or directly
  between nearby devices (§7).
- Voyages: multi-day passage log, routes and waypoints with live navigation data,
  and boat instruments over Wi-Fi (NMEA 0183 / Signal K).
- Easy for contributors and coding agents to work on.

**Non-goals (v1)**

- Android or Wear OS.
- Certified speed records (GPS-TC style). Ours are personal bests.
- A certified chartplotter or ECDIS. Voyages are a navigation aid: offline NOAA chart
  tiles, routes and alarms, all labeled "not for navigation"
  ([voyage-navigation.md](voyage-navigation.md)). No licensed (S-63) charts.
- Weather routing, AIS, satellite (offshore) tracking.
- Social feed, comments, likes.
- A MadeGood server, accounts, web app, public session pages or live position sharing
  for people ashore (#336). Sharing is a file or image through the share sheet.

---

## 2. Stack (decided)

| Area | Choice |
|---|---|
| iOS + watchOS apps | Swift 6, SwiftUI, HealthKit, CoreLocation, CoreMotion, Swift Charts, MapKit (sessions are stored as files, see §8 Phase 1 task 4) |
| Xcode project | Tuist (generated project; no `.xcodeproj` merge conflicts) |
| Shared algorithms | `WaterKit` Swift package (pure Swift, no Apple-only frameworks, so it tests on Linux CI) |
| Device sync | CloudKit private database (iCloud) and Network framework (nearby, TLS 1.2 ECDHE-PSK with a pre-shared key; Network.framework can't do TLS 1.3 with one); records sealed on device with CryptoKit (AES-256-GCM, HKDF-SHA256) under a key kept in the Keychain (§7) |
| Website | Static HTML and CSS in `site/`, served as Cloudflare static assets: no Worker code, API, database or cookies |
| Weather | Apple WeatherKit on iPhone |
| Tooling | pnpm + Biome (site), swift-format, GitHub Actions |
| Minimum OS | iOS 26 / watchOS 26 (needed for iPhone-only workout sessions) |

**Weather provider decision.** Apple WeatherKit is the sole weather provider. The iPhone uses Apple WeatherKit for local conditions and the optional sailing wind
comparison. It sends a fixed 0.1° × 0.1° grid cell (about 11 km per side at the equator)
instead of an exact GPS fix.

---

## 3. Repository layout

```
apps/apple/                 Tuist project
  Project.swift
  App/                      iOS app target
  Watch/                    watchOS app target
  Widgets/                  widgets, complications, Live Activity
  Shared/                   code shared by iOS + watch (session engine, sensors, storage)
  Config/                   xcconfigs; Local.xcconfig (gitignored) holds team ID + bundle prefix
packages/WaterKit/          Swift package: models, filters, analyzers, track codec, replay CLI
site/                       static landing, privacy and support pages (no server code)
fixtures/                   small anonymized sessions + ground-truth labels (see §9)
scripts/                    fetch-fixtures, anonymize-track, codegen
docs/                       this plan, architecture notes, metric definitions
AGENTS.md                   conventions for coding agents (commands, layout, rules)
LICENSE  NOTICE  CONTRIBUTING.md (DCO)  CODE_OF_CONDUCT.md  SECURITY.md
```

---

## 4. Architecture

### 4.1 Data flow

```
Watch sensors ──► Session engine (Shared) ──► live analyzers ──► watch UI
      │                    │
      │ mirrored workout   └──► local store (recording + track files)
      ▼                                   │
iPhone (live view / standalone session)   │ on finish: post-analysis (WaterKit)
                                          ▼
                         device sync: seal each record on the device (§7)
                                 │                          │
                    CloudKit private database      nearby devices (TLS-PSK)
                     (ciphertext only)                      │
                                 └──────► your other iPhones/iPads: open, merge
```

- The **watch never talks to the network for sync**. It hands finished sessions to the phone
  (`WCSession.transferFile`, large files in parts; see [watch-transfer.md](watch-transfer.md)). During a session, live data goes to the phone through
  HealthKit workout mirroring (`startMirroringToCompanionDevice`, `sendToRemoteWorkoutSession`).
- A watch session **survives a crash**: the relaunched app takes back the HealthKit workout
  (`recoverActiveWorkoutSession`) and goes on with the same recording
  ([formats.md](formats.md), "Continuing a recording"). If HealthKit doesn't answer in time,
  the recording is sent as an interrupted one, and the app asks again later to end the workout.
- The **iPhone can run sessions alone** (`HKWorkoutSession` on iOS 26), which matters
  for motorboating and phone-in-a-drybag use. Such a session goes on after a crash as a watch
  session does, if it has a HealthKit workout. Until HealthKit answers, the recording is not
  listed, synced or analyzed; if it can't go on, it stays in History as an interrupted one. An
  iPhone launched after a restart can't read the recording before the first unlock, so nothing
  is decided or ended until then. A user who chooses Don't Resume keeps the recording, and the
  app ends the workout unless a new session or countdown has begun. A
  session mirrored from the watch is the watch's: the phone never takes it over or ends it.
- **Device-generated UUIDs** for sessions, so sync is idempotent and retryable.

### 4.2 Sensors

| Signal | API | Rate |
|---|---|---|
| Location, speed, course | `CLLocationUpdate.liveUpdates(.fitness)` + `CLBackgroundActivitySession` (iPhone) | 1 Hz |
| Route for Health | `HKWorkoutRouteBuilder` | — |
| Heart rate, energy | `HKLiveWorkoutBuilder` | ~0.2–1 Hz |
| Motion (strokes) | `CMMotionManager` device motion (all watches); `CMBatchedSensorManager` where available | 50–100 Hz |
| Heading | `CLLocationManager` heading (watch Series 5+, iPhone) | ~1 Hz |

Use **Doppler speed** (`CLLocation.speed`) for all speed metrics, not speed derived
from position changes.

### 4.3 WaterKit design

```swift
struct Sample { /* enum: .gps(GPSFix) .hr(HRSample) .motion(MotionSample) .heading(...) .event(...) */ }

protocol LiveAnalyzer {            // causal, runs on device during the session
    mutating func ingest(_ s: Sample)
    var snapshot: LiveMetrics { get }
}

protocol PostAnalyzer {            // non-causal, runs on the whole track after the session
    func analyze(_ track: Track, context: AnalysisContext) -> SportSummary
}
```

- One live + one post analyzer per sport, chosen through a `SportProfile` registry.
- Post-analysis can improve on live (e.g. wind direction needs the whole track).
- `analyzerVersion` is stored with every summary so sessions can be re-analyzed later.
- All units SI inside (m, s, m/s, degrees true). Converted only at display time.
- `waterkit-replay` CLI: `swift run waterkit-replay <session> [--sport kayak]` prints
  metrics. Used by tests, agents, and algorithm work.

### 4.4 Formats

**Raw recording (debug/research only, local):** a session folder with one NDJSON file
per stream (`gps.ndjson`, `motion.ndjson`, `hr.ndjson`, `events.ndjson`, `meta.json`),
zipped for export. Large (~50 MB/h at 100 Hz) but trivial to read and inspect.

**Track v1 (stored + synced):** gzipped JSON, column-oriented:

```json
{
  "v": 1,
  "sessionId": "uuid", "sport": "sailing", "startedAt": "2027-05-01T10:00:00Z",
  "gps":   { "t": [0,1,2], "lat": [...], "lon": [...], "spd": [...], "crs": [...], "hacc": [...] },
  "hr":    { "t": [...], "bpm": [...] },
  "events":[ { "t": 312.4, "type": "tack", "data": { "durationS": 8.1, "speedLossPct": 22 } },
             { "t": 900, "type": "lap" }, { "t": 1200, "type": "mob" } ],
  "summary": { ... SportSummary ... },
  "analyzerVersion": "1.0.0"
}
```

Raw recordings sync between the user's own devices with the rest of the session, sealed
like every other record.

Exports: GPX (all), FIT and TCX (Phase 3+).

---

## 5. Sport metrics and algorithms

Metric definitions get their own doc (`docs/metrics.md`) as each one is built.

### Shared (all sports)
- Duration, moving time, distance, average/max speed (max = best 2 s and 10 s average,
  never a single fix), splits/laps, heart-rate zones, calories (HealthKit).
- GPS cleaning: drop fixes with `hacc > 25 m`, reject implausible acceleration jumps,
  light smoothing of course over ground.
- Auto-pause: per sport (on for paddling, off by default for sailing/motor).
- **Man-overboard**: one tap or the Action button marks position and time, then shows
  bearing and distance back to it.

### Paddling (kayak, canoe, SUP)
- **Stroke detection:** user acceleration + rotation rate → project onto the main axis of
  movement (PCA over a 5 s window) → band-pass 0.3–3 Hz → peak detection with an
  adaptive threshold and a minimum gap between strokes.
- Kayak: one wrist cycle = 2 strokes (left + right). Canoe/SUP: one cycle = 1 stroke,
  with side-switch detection from the change in wrist orientation.
- Metrics: stroke rate (SPM), stroke count, distance per stroke, side balance/switches,
  splits, intervals.
- **Accuracy target:** stroke count within ±3 %, SPM within ±2 against the labeled fixtures.

### Sailing
- **Maneuvers:** smoothed course change > 60° within ≤ 20 s, with a speed dip.
  Tack vs gybe decided by whether the bow crossed the wind (upwind) or downwind.
- **Wind direction:**
  - Post-session: upwind course histogram → two peaks 70–110° apart → wind direction
    is the line midway between them. The optional Apple Weather prior can resolve
    which of the two opposite directions is correct.
  - Live: a user-set direction or an estimate after the first two tacks.
- VMG = SOG × cos(true wind angle); upwind/downwind VMG, pointing angle, time and
  distance on each tack.
- **Race tools:** countdown timer (5-4-1-0, sync to the nearest minute, haptics), ping the
  pin and boat ends of the start line, distance to the line, time to burn.
- **Accuracy target:** ≥ 95 % of labeled tacks/gybes detected, < 5 % false positives,
  wind within ±10° of the label.

### Windsurfing / wing
- Speedsurfing categories from Doppler speed: 2 s peak, 10 s average, best 5×10 s,
  100 m, 500 m, nautical mile, 1 hour, alpha 500 (fastest out and back of up to 500 m
  through one turn, normally a gybe, ending within 50 m of its start). 5×10 s takes
  one 10 s per run.
- Gybe count, % of time planing (speed above a per-user threshold).

### Motorboating
- Trip log in nautical miles, speed, engine time, fuel estimate (user enters burn rate).
- **Anchor alarm** (iPhone-first): set the anchor point and radius; alert when GPS drifts
  outside it, with a short delay to ignore one-off jumps. Runs in the background for hours.
- Not saved as a Health workout unless the user opts in.

---

## 5b. Voyages mode

A **Voyage** (e.g. "Summer cruise to Catalina") groups **Legs** (one departure to one
arrival). Each leg has a track, log entries, and optionally a planned **Route** (ordered
waypoints). Voyages reuse the Sessions engine, track format, and device sync.

### Passage log
- iPhone records (iPad later); the watch is a companion for glances, MOB, and quick log
  entries. Recording uses `CLLocationUpdate.liveUpdates(.otherNavigation)` +
  `CLBackgroundActivitySession`, with no HealthKit workout.
- Adaptive sampling for multi-day battery life: 1 Hz for display, stored every 5–10 s
  underway (more often when turning), and a low-power mode when moored or anchored
  that wakes on movement. Auto-detects departure and arrival.
- Log entries: one-tap buttons (engine on/off, reef/sail change, waypoint passed,
  watch change, note, photo) plus an automatic hourly entry (position, COG, SOG,
  barometric pressure from the iPhone barometer, wind from instruments or Apple Weather).
- Stats: distance, time underway, time under sail vs motor, day's runs (noon to noon),
  nights at sea, average/max speed. Export the log as PDF/CSV and the track as GPX.

### Routes and waypoints
- Plan routes on the phone (synced between the user's devices), import/export GPX routes.
- Following a route: active waypoint, bearing and distance to it, cross-track error,
  velocity made good on course, ETA / time to go, auto-advance on arrival radius,
  laylines to the waypoint when wind is known.
- Alarms: off course, arrival and lost GPS. Bearings true or magnetic (World Magnetic
  Model declination in WaterKit).
- Charts: MapKit with NOAA chart tiles (US) from regional MBTiles the person downloads
  from NOAA ahead of time; nothing is fetched while sailing. NOAA's files date from May
  2024, so they are labeled out of date (#387 looks at current ENCs). Clearly labeled
  "not for navigation". Design and tasks: [voyage-navigation.md](voyage-navigation.md).

### Sharing a voyage
- No live tracking for people ashore (§1 non-goals). A voyage or leg is shared as a GPX
  file, a PDF/CSV log or a summary image through the share sheet.

### Boat instruments (NMEA)
- Connect over the local network to a Wi-Fi gateway: **NMEA 0183** over TCP/UDP
  (most gateways convert NMEA 2000) and **Signal K** (open-source JSON over WebSocket).
- Sentences/paths: wind (MWV), depth (DPT/DBT), boat speed (VHW), heading (HDG),
  position (RMC), engine RPM, transducer data (XDR).
- Derived: true wind from apparent wind + boat speed + heading, measured polars,
  depth log, engine hours. Feeds sailing metrics (better VMG and tack detection) in
  both Voyages and Sessions.
- Parser lives in WaterKit (pure Swift) and is tested against recorded NMEA logs.
- Needs the iOS Local Network permission.

---

## 6. App UX

### Watch
1. **Start:** sport tiles (last used first) → optional race countdown → go.
2. **Session pages** (swipe):
   - Metrics: 3–4 big fields, configurable per sport.
   - Sport page: strokes/SPM, or maneuvers + VMG + wind arrow, or speed categories.
   - Map with track and MOB marker.
   - Controls: pause, lap, end, water lock, MOB.
3. **Summary** after End, then sync to the phone.
- Action button (Ultra): start / lap / MOB (configurable). Haptics for laps, timer,
  alarms. Complication to start a session.

### iPhone
- **Tabs:** Sessions, Voyages, History, Settings.
- **Voyages tab (Phase 5):** active voyage dashboard (speed, COG, next waypoint, XTE,
  ETA, wind/depth when instruments are connected), log entry buttons, route planner,
  instrument connection.
- **Home:** start button, sport picker, recent sessions.
- **Live:** mirrored from the watch or standalone; Live Activity on the Lock Screen.
- **Session detail:** map colored by speed, maneuver/stroke markers, stats, Swift Charts
  (speed, HR, SPM), maneuver list, splits, share (GPX, summary image) and export.
- **History:** list + simple totals.
- **Settings:** units (kn / km/h / mph, m / nm / mi), per-sport fields, auto-pause,
  Health permissions, device sync (iCloud and nearby, §7), data export.

### Website
Static pages only: `/` landing (what it is, download, GitHub), `/privacy`, `/support`.
No sign-in, no session pages, no API.

---

## 7. Device sync (#336)

Sync is off until the user turns it on, and it only ever connects the user's own
devices. MadeGood has no server; the user's data never reaches anyone in a form they
can read.

### Records
- Everything that syncs is a **record** with a stable logical ID: a session's recording
  (raw streams + `track.json.gz`), its trim, its details (name, notes, wind), a voyage
  (index entry and log), a leg's position journal, settings, and **tombstones** for
  deletions. Session, voyage and leg IDs stay the device-generated UUIDs.
- Each record carries a hybrid-logical-clock stamp `[revision ms, device ID]`, as the
  settings sync does. Merges are last-writer-wins per record; recordings are immutable,
  so only small records (trims, details, voyage metadata) ever conflict. A tombstone
  wins over any older stamp, and Recently Deleted keeps its 30-day undo on every device.

### Encryption
- One 256-bit **sync key** per person, generated on the first device that turns sync on.
  HKDF-SHA256 derives separate keys from it: one seals records, one names them, one
  authenticates nearby connections, and one fingerprints the key.
- A record leaves the device only as an **envelope**: AES-256-GCM in 1 MiB chunks, each
  with a fresh random nonce and authenticated data that binds the key ID, the record's
  logical ID, its stamp, the chunk index and the final-chunk flag. Chunks can't be
  reordered, truncated, replayed into another record or rolled back undetected.
- The transport sees an **opaque name** (HMAC-SHA256 of the logical ID under the naming
  key), the envelope's size and coarse timing; never the sport, dates, names or places.

### Transports
- **iCloud (default):** the CloudKit private database of the user's iCloud account, one
  custom zone, one record type holding the opaque name and the envelope (as a `CKAsset`
  above 512 KiB), fetched with zone change tokens and pushed with silent CloudKit
  subscriptions. The sync key lives in the **iCloud Keychain** (synchronizable item),
  which is end-to-end encrypted, so it reaches the user's other devices without Apple
  being able to read it. Neither depends on Advanced Data Protection. A key-check record
  in the zone, created with a conditional save, decides which key wins when two devices
  turn sync on at once.
- **Nearby:** devices on the same network find each other with Bonjour and connect over
  TLS 1.2 (ECDHE-PSK with ChaCha20-Poly1305; Network.framework fails TLS 1.3 with an
  external pre-shared key) with a pre-shared key derived from the sync key, so only the
  user's own devices can connect. Pairing a device that has no iCloud Keychain copy of the key uses a QR
  code shown on a device that has it (scanned with the camera), and both screens show the
  key fingerprint. Envelopes are exchanged as they are stored for iCloud, so each record
  is still end-to-end encrypted inside the connection.
- Both transports can be on together. A device that has the key can always read what the
  other transport delivered.

### Turning it off and losing the key
- Turning sync off stops both transports. "Remove from iCloud" deletes the zone. Neither
  touches local recordings.
- Losing every device and the iCloud Keychain loses the key: the ciphertext in iCloud
  can't be recovered by anyone, including MadeGood. Settings says so before sync starts,
  and data export (zip) stays available as a backup.

---

## 8. Phases

Each phase ends with a checkable exit criterion. Tasks are sized for one agent PR each.

### Phase 0: Foundations
1. Repo hygiene: LICENSE, NOTICE, CONTRIBUTING (DCO), CODE_OF_CONDUCT, SECURITY, AGENTS.md, issue/PR templates.
2. Tooling: pnpm workspace, Biome, Tuist project with iOS + watch targets, `Local.xcconfig.example`.
3. WaterKit skeleton: `Sample`/`Track` models, track v1 codec, raw NDJSON reader, unit tests.
4. **Raw recorder app:** watch + phone start/stop a HealthKit workout and log GPS, motion
   (100 Hz), HR, heading, and manual "mark" events to NDJSON; watch → phone transfer;
   share the zip from the phone (AirDrop/Files).
5. `waterkit-replay` CLI reads a raw session and prints basic stats.
6. Web skeleton: Worker with `/api/health`, React page, D1 + R2 bindings, first migration,
   deployed to a preview URL.
7. CI: WaterKit tests (Linux), iOS/watch build (macOS runner), web lint/typecheck/test.
8. `scripts/anonymize-track` and the fixtures layout (§9).

**Exit:** a real paddle and a real sail recorded on the water, the files open in the replay CLI, CI is green.

### Phase 1: MVP tracker (paddling + basic sailing)
1. Session engine in `Shared/`: sensor pipeline, GPS cleaning, auto-pause, laps.
2. Watch session UI: start flow, metrics page, map page, controls, summary.
3. iPhone: mirrored live view + standalone sessions + Live Activity.
4. Storage: track files on disk are the store (raw recording + track v1, docs/formats.md), with an in-memory analysis cache keyed by recording, settings and trim; watch → phone handoff. Decided against SwiftData: the files already back history, sync, export and the website, and a second store would need its own migrations.
5. HealthKit save (workout + route + HR), correct activity type per sport.
6. iPhone history + session detail (map colored by speed, stats, speed/HR charts).
7. GPX export, units settings.
8. TestFlight pipeline.

**Exit:** 10 real sessions on TestFlight with no crashes or data loss; a 3-hour watch session finishes with battery to spare (target ≤ 20 %/h).

### Phase 2: Sport intelligence
1. Paddling stroke detection (live + post) and the paddling sport page.
2. Sailing maneuver detection, wind estimation (+ Apple Weather), VMG, sailing sport page.
3. Race countdown + start line.
4. Windsurf speed categories + speed page.
5. Motorboat profile: nm log, fuel estimate, anchor alarm.
6. Man-overboard on watch and phone.
7. Post-session analysis screens (maneuver list, stroke charts, speed bests).
8. `docs/metrics.md` with each definition.

**Exit:** every metric meets its accuracy target on the fixture set in CI.

### Phase 3: Device sync (replaces the Cloudflare backend and website, #336)
The Cloudflare backend and website that first filled this phase were removed in favor of
on-device storage and end-to-end encrypted sync (§7).
1. Remove the Worker, API, OpenAPI client, accounts and server uploads; replace the
   website with static landing, privacy and support pages.
2. Sync core: records, stamps and merge, the sealed envelope and opaque names, key
   handling, and tests that run on Linux.
3. iCloud transport: CloudKit zone, change tokens, subscriptions, the key in iCloud
   Keychain, the key-check record.
4. Nearby transport: Bonjour + TLS-PSK, QR pairing with fingerprints.
5. Settings and status UI (on/off per transport, last synced, pairing, remove from
   iCloud), privacy policy and App Store privacy answers.

**Exit:** a session recorded on the watch appears on a second iPhone or iPad signed in to
the same iCloud account within a minute of reaching the first iPhone, and on a nearby
device with iCloud off; the CloudKit dashboard shows only opaque names and ciphertext.

### Phase 4: Public launch (Sessions)
- App Store review: privacy nutrition label, HealthKit and background location
  justifications, account deletion, screenshots.
- Landing page, docs (`metrics.md`), roadmap issues for contributors.

### Phase 5: Voyages
1. Voyage/leg/log-entry models, adaptive multi-day recording on iPhone, auto departure/arrival.
2. Log entry UI (one-tap buttons, hourly automatic entries, barometer), voyage stats, PDF/CSV export.
3. Voyages through device sync (voyage, log and leg-journal records).
4. Routes and waypoints ([voyage-navigation.md](voyage-navigation.md)): WaterKit route
   models, GPX routes and the route follower (bearing, distance, XTE, VMC, ETA,
   arrival); planner on phone; following a route with alarms; route sync records; NOAA
   chart tiles with offline regions.
5. Watch companion: voyage glance, next waypoint, MOB, quick log entry.

**Exit:** a real overnight passage recorded with ≤ 25 % phone battery per 24 h
(screen off), synced to a second device, and a route followed with correct XTE/ETA.

### Phase 6: Boat instruments
1. NMEA 0183 (TCP/UDP) and Signal K clients, connection UI, Local Network permission.
2. WaterKit parser + recorded NMEA fixture logs.
3. True wind, depth log, engine hours (auto engine on/off log entries), measured polars.
4. Use instrument wind in sailing metrics for Sessions and Voyages.

**Exit:** tested on at least two gateway brands or a Signal K server; true wind within
±5° of the boat's own instruments.

### Sport additions
Improvements to the sports already in the app, outside the phase sequence: spoken cues,
back to launch and a turnaround alert, personal records, paddling targets and interval
workouts, side balance, sailing marks and laylines, tack loss, start review, live
shifts, own target speeds, windsurf run callouts and alpha helper, wing foil time, and
motorboat fuel range, speed limit and engine-hours reminders. The list, issues and
status are in [roadmap.md](roadmap.md#sport-additions). These stay within §1: no
certified records, and anything shown as a bearing is "not for navigation".

### Later
Segments and leaderboards, clubs/regattas, tides and currents (NOAA), weather
routing, AIS targets, iPad chartplotter layout, more sports (rowing, wing, kite,
outrigger, dragon boat).

---

## 9. Testing

- **Fixtures:** `fixtures/<sport>/<name>/` with `track.json.gz` (or a trimmed raw folder)
  and `labels.json` (true stroke count, maneuver timestamps, wind direction), labeled
  from video or manual counting.
- **Anonymize before committing:** `scripts/anonymize-track` shifts coordinates to a fake
  origin and drops timestamps' absolute date. This keeps speed and heading but hides
  where you sail. Full raw corpus lives in a public R2 bucket, pulled by `scripts/fetch-fixtures`.
- **WaterKit:** unit tests per filter/analyzer + accuracy tests over all fixtures with
  thresholds (§5). Runs on Linux CI.
- **Apps:** simulator location playback from GPX for UI flows; snapshot tests for key screens later.
- **Device sync:** the sync core's tests (envelope, merge, tamper and rollback cases)
  run on Linux; transports are tested against in-memory fakes, and on real devices for
  the Phase 3 exit.

---

## 10. Decisions still open

| Decision | Needed by | Notes |
|---|---|---|
| Apple Developer account (team ID) | Phase 0 task 4 | Needed for device builds, HealthKit, TestFlight |
| ~~TestFlight via Xcode Cloud or GitHub Actions + fastlane~~ | Phase 1 | Decided: GitHub Actions with plain `xcodebuild` and an App Store Connect API key, no fastlane (docs/releasing.md) |
| ~~Fixture data hosting: public R2 bucket vs Git LFS~~ | Phase 0 | Decided: public R2 bucket, with checksums pinned in Git (fixtures/README.md) |
| Charts outside the US: own vector charts from ENC (MapLibre) or the Navionics SDK | After Phase 5 task 4 | US NOAA tiles on MapKit first ([voyage-navigation.md](voyage-navigation.md#charts)); either option changes §2 or the privacy label |

## 11. Risks

- **GPS on the wrist is noisy** (1 Hz, arm movement, wet antenna); Ultra's dual-frequency GPS helps. Mitigate with Doppler speed and windowed bests.
- **Battery** with GPS + 100 Hz motion + screen. Mitigate by lowering the motion rate when not paddling and using always-on display dimming.
- **Stroke detection varies** with paddle style and which wrist the watch is on. Mitigate with a varied fixture set and a short in-app calibration.
- **App Store review** of background location for motorboat/anchor use. Justify clearly; anchor alarm is a recognized safety use.
- **Losing the sync key** loses the iCloud copy. Mitigate with iCloud Keychain, QR
  pairing to more devices, a clear warning and the zip export.
- **CloudKit quotas** count against the user's iCloud storage; raw recordings are large.
  Show the size and let the user leave raw streams out of sync.
- **Navigation liability.** Routes and charts must be labeled "not for navigation", with a
  first-run disclaimer; never present OpenSeaMap or NOAA tiles as official charts, and
  never claim a route is clear of hazards.
- **Chart services** can change terms, go down or move. NOAA charts are downloaded per
  region and kept on the device. NOAA's MBTiles stopped updating in May 2024 (#380).
- **Multi-day background recording** on iPhone can be killed by iOS or drain the battery.
  Mitigate with adaptive sampling, recovery after relaunch, and a dropout indicator.
- **Instrument variety.** NMEA output differs across gateways; rely on recorded logs from
  real boats and Signal K as the common format.
