# Voyage navigation: routes, charts and following a route

The plan for Phase 5 task 4 (PLAN §5b, "Routes and waypoints", and §8). Voyages are
compiled only into Debug builds (`MADEGOOD_VOYAGES`) until Phase 5 ships, so nothing here
reaches Release before then.

MadeGood becomes a navigation **aid** on the water: real nautical charts, routes and
waypoints, live data for the leg ahead, and alarms. It is not a certified chartplotter or
ECDIS (PLAN §1 non-goals). Every chart, route and bearing screen says "Not for
navigation", a first-run notice says what the app can't do, and the app never claims a
route is safe.

## What the app has today

- Every map is a SwiftUI `Map` on Apple's standard style: session replay, the live views,
  the anchor alarm, man overboard and the watch. None draws a tile layer.
- Voyages record legs with typed and spoken log entries (#53, #217, #310).
- WaterKit has route models, GPX routes, `RouteFollower` and magnetic declination (#376).
  The iPhone stores routes (formats.md, "Route library (iPhone)") and plans them on the
  SwiftUI `Map`: Voyages > Routes, with GPX import and export through the share sheet
  (#377). It follows a route with the active leg's positions: the dashboard, alarms, the
  Live Activity, true or magnetic bearings, north-up or course-up and a night palette
  (#378; metrics.md, "Following a route"). Routes and waypoints sync between the
  person's iPhones over iCloud and nearby (#379; formats.md, "Route and waypoint
  records"). There is no chart yet.
- WaterKit has the spherical geometry a route needs: distance and initial bearing
  (`Stats/Geo.swift`), and cross-track and along-track distance from a great circle
  (`Stats/StartLine.swift`). It writes GPX (`Export/GPXWriter.swift`) but doesn't read it.

## Charts

| Option | Coverage | Summary |
|---|---|---|
| **A. NOAA chart tiles on MapKit (chosen)** | US waters | NOAA's Chart Display Service renders the official NOAA ENC charts as raster tiles, updated weekly, and offers regional MBTiles downloads. The app draws them over Apple's map with `MKTileOverlay`. Fits the decided stack (§2). |
| B. Own vector charts from NOAA ENC (S-57) | US waters | Convert the S-57 cells to vector tiles in CI (for example GDAL, then tippecanoe, to PMTiles), host them as static files and draw them with MapLibre Native. Own symbology, safety depth, night palette, hazard checks along a route. A new map library (a §2 change), a weekly pipeline and tile hosting. |
| C. Garmin Navionics Mobile SDK | Worldwide | Closed binary with a developer token; charts sold through an in-app purchase plan. The only practical worldwide source, but paid, unusable in forks, and its data collection would have to be checked against "Data Not Collected". |

Option A first. B or C is a later decision (PLAN §10), driven by demand outside the US
and by whether hazard checking along a route is wanted.

### Option A in detail

- **Map view.** SwiftUI `Map` has no tile overlays, so the voyage chart is an `MKMapView`
  in a `UIViewRepresentable` (`VoyageChartView`): an `MKTileOverlay` subclass serves
  tiles from local MBTiles files (SQLite, read with the system `libsqlite3`), with the
  route, track and boat as overlays and annotations. Other screens keep the SwiftUI `Map`.
- **NOAA charts offline.** The person downloads a region's MBTiles from NOAA directly;
  no MadeGood server is involved. The file lives in Application Support, excluded from
  sync and iCloud Backup, with its NOAA edition date shown and a weekly "update
  available" check. The chart layer works with no network once a region is downloaded.
- **Seamarks.** OpenSeaMap's seamark overlay as an optional online layer over the base
  map, with attribution. Its tile usage policy is checked before implementation; no
  bulk downloads from its servers. Offline seamarks would need tiles rendered from
  OpenStreetMap data ourselves and are out of scope for now.
- **Outside the US**, the route, navigation data and alarms all still work on Apple's
  map; there is just no chart layer.
- **Labels.** NOAA says its chart display service is not suitable for navigation; every
  chart screen carries "Not for navigation" and the source and date of the chart shown.

## Routes and waypoints

- **Models (WaterKit):** `Waypoint` (UUID, name, latitude, longitude, arrival radius in
  m) and `Route` (UUID, name, ordered waypoint IDs, created and modified dates). Reusable
  waypoints are shared between routes. SI units and degrees true inside, as everywhere.
- **Legs** are great circles between waypoints, matching the cross-track geometry WaterKit
  already has. Over coastal distances a great circle and a rhumb line are close; the
  planner shows each leg's distance and initial course.
- **GPX:** a WaterKit `GPXReader` for `<rte>`/`<rtept>` and `<wpt>`, and route export in
  `GPXWriter`. Import never trusts names or extensions beyond plain text.
- **Planner (iPhone):** tap to add, drag to move, insert and delete waypoints on the
  chart; reverse a route; total distance and the time at a planned speed.
- **Storage and sync:** routes and waypoints are files beside the voyage store, and sync
  as new record kinds (`route`, `waypoint`, with tombstones). SyncKit and
  docs/formats.md (Sync envelope v1) define them before any transport sends one. An
  edit stamps all the records it changed with one stamp, and a route carries the
  waypoints it uses, so a waypoint deleted while a newer edit still uses it comes back.

## Following a route

A `RouteFollower` in WaterKit, causal like a live analyzer, takes GPS fixes (Doppler
speed and course over ground) and the active route, and reports:

- active waypoint, bearing to it and distance to it
- cross-track error from the leg, with side (steer port or starboard)
- velocity made good on course (VMC) toward the waypoint
- time to go and ETA for the waypoint and the route end, from VMC smoothed over a window,
  with no ETA while VMC is too low to mean anything
- arrival when inside the arrival radius, or on passing the perpendicular at the waypoint;
  then auto-advance to the next leg
- laylines to the waypoint when the wind direction is known (from the sailing wind
  estimate now, instrument wind in Phase 6)
- position age: the data shows as stale after a few seconds without a fix

Bearings are degrees true inside. Steering is often by magnetic compass, so the app shows
true or magnetic by setting, with declination from the World Magnetic Model computed in
WaterKit (public-domain coefficients, pure Swift, valid dates checked).

**Alarms:** off course (cross-track error beyond a limit), arrival at a waypoint and at
the end of the route, and lost GPS. They use the haptics priority gate (#308) below man
overboard and the anchor alarm, and spoken cues when those are on.

**Screens:** a voyage dashboard with the next waypoint, cross-track error, VMC and ETA;
north-up or course-up chart; a red night palette for the chart chrome; the next waypoint
on the Live Activity; and the watch companion's next-waypoint glance (#126).

## Privacy

Chart and seamark requests go from the phone to NOAA and OpenSeaMap: they see the
phone's IP address and which tiles it asks for, which shows roughly where the person is
or plans to go. Downloading a region tells NOAA only the region. `/privacy` and
docs/app-store.md say so before the chart layer ships, as they do for WeatherKit. These
are third parties the person reaches through the app, not data MadeGood collects. Routes
and waypoints stay on the device and in the person's own encrypted sync.

## Testing

- WaterKit unit tests on Linux: GPX route round trips; cross-track error, VMC, ETA and
  arrival against worked examples (including legs across the antimeridian and near the
  poles, and zero-length legs); declination against the World Magnetic Model's published
  test values.
- A replayed fixture track that follows a planned route, with expected waypoint
  arrivals and cross-track error, for the Phase 5 exit (#127).
- iPhone UI tests with a demo route and a bundled tiny MBTiles file (no network).
- On the water: an overnight passage with a route, for the Phase 5 exit.

## Tasks

Each is one pull request, in order. #124 tracks them.

1. WaterKit: `Waypoint`, `Route`, GPX route reader and writer, `RouteFollower`,
   declination. Tests only, no UI.
2. iPhone: route storage, the planner on the SwiftUI `Map`, GPX import and export.
3. iPhone: following a route: dashboard, alarms, Live Activity, true or magnetic setting.
4. Sync: `route` and `waypoint` records in SyncKit, formats.md and the app.
5. Charts: `VoyageChartView` (`MKMapView` with `MKTileOverlay`), NOAA region downloads
   from MBTiles, the OpenSeaMap seamark layer, chart source and date labels, privacy
   texts.
6. Watch: next waypoint, as part of the watch companion (#126).

## Still to verify

- NOAA's regional MBTiles sizes and update cadence, and that the ENC user agreement
  covers an app that downloads them for the person (MadeGood redistributes nothing).
- OpenSeaMap's tile usage policy for an app that shows its overlay.
- `MKTileOverlay` memory and battery over a multi-hour passage with the screen on.
