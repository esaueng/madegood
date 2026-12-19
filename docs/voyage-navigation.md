# Voyage navigation: routes, charts and following a route

The plan for Phase 5 task 4 (PLAN §5b, "Routes and waypoints", and §8). Voyages are
compiled into builds with `MADEGOOD_VOYAGES`: Debug, and Release (TestFlight) since 1.1
(docs/releasing.md, "Voyages").

MadeGood becomes a navigation **aid** on the water: real nautical charts, routes and
waypoints, live data for the leg ahead, and alarms. It is not a certified chartplotter or
ECDIS (PLAN §1 non-goals). Every chart, route and bearing screen says "Not for
navigation", a first-run notice says what the app can't do, and the app never claims a
route is safe.

## What the app has today

- The voyage chart (`VoyageChartView`, #380) draws NOAA tiles over Apple's map. Every
  other map is a SwiftUI `Map` on Apple's standard style: session replay, the live views,
  the anchor alarm, man overboard and the watch.
- Voyages record legs with typed and spoken log entries (#53, #217, #310).
- WaterKit has route models, GPX routes, `RouteFollower` and magnetic declination (#376).
  The iPhone stores routes (formats.md, "Route library (iPhone)") and plans them on the
  SwiftUI `Map`: Voyages > Routes, with GPX import and export through the share sheet
  (#377). It follows a route with the active leg's positions: the dashboard, alarms, the
  Live Activity, true or magnetic bearings, north-up or course-up and a night palette
  (#378; metrics.md, "Following a route"). Routes and waypoints sync between the
  person's iPhones over iCloud and nearby (#379, #386; formats.md, "Route and waypoint
  records"). NOAA chart regions download for offline use and draw over the map, or alone
  with Charts Only (#380). The watch shows the next waypoint and the route alarms from
  the phone (#381).
- All six tasks below are merged; #124 tracked them. What is left is checking them on
  devices ("Still to verify") and current ENCs on the device (#387).

## Charts

| Option | Coverage | Summary |
|---|---|---|
| **A. NOAA chart tiles on MapKit (chosen)** | US waters | NOAA's Chart Display Service (NCDS) renders NOAA's ENC charts as raster tiles and offers them as regional MBTiles downloads. The app draws them over Apple's map with `MKTileOverlay`. Fits the decided stack (§2). The MBTiles files have not changed since 28 May 2024 (see below). |
| B. Own vector charts from NOAA ENC (S-57) | US waters | Convert the S-57 cells to vector tiles in CI (for example GDAL, then tippecanoe, to PMTiles), host them as static files and draw them with MapLibre Native. Own symbology, safety depth, night palette, hazard checks along a route. A new map library (a §2 change), a weekly pipeline and tile hosting. |
| C. Garmin Navionics Mobile SDK | Worldwide | Closed binary with a developer token; charts sold through an in-app purchase plan. The only practical worldwide source, but paid, unusable in forks, and its data collection would have to be checked against "Data Not Collected". |

Option A first. B or C is a later decision (PLAN §10), driven by demand outside the US
and by whether hazard checking along a route is wanted.

### Option A in detail (#380)

The rule: the app downloads whole chart regions ahead of time and never fetches chart
tiles while sailing.

- **Regions.** NOAA lists its 47 NCDS regions in one public ArcGIS layer
  (`gis.charttools.noaa.gov/.../MarineChart_Services/ncds_tilecache_metadata/MapServer/0`),
  the same list its download page reads: name (`ncds_19c`), file date, size and outline.
  One query returns every region. The region picker draws the outlines over Apple's map
  and lists the regions, with the ones on screen first. The app builds each download URL
  itself (`distribution.charts.noaa.gov/ncds/mbtiles/<name>.mbtiles`) and never follows a
  URL from NOAA's answer.
- **Frozen files.** Checked on 2026-12-17: every region is dated 28 May 2024, 35 to 777 MB
  each (about 21 GB for all 47), and community reports say the MBTiles stopped updating
  then. NOAA's live tile service has bulk download turned off (`exportTilesAllowed: false`),
  so it is not a way around this. The app uses the May 2024 files and says so: every chart
  screen shows the edition with "out of date" (more than 180 days old), and the Charts
  screen explains that they miss later changes. #387 looks at drawing NOAA's weekly ENCs on
  the device instead.
- **Storage.** `ChartStore`: the MBTiles files and a `charts.json` index (ID, title,
  source, NOAA's edition date, size, bounds) in an app-owned `Charts` directory in
  Application Support, excluded from iCloud Backup and never synced. Every file is opened
  and checked before it is added: raster tiles (PNG, JPEG or WebP) in a `tiles` table or
  view. Downloads go straight from NOAA in an ephemeral `URLSession` (no cookies or
  cache), one at a time, with progress and Cancel.
- **Update check.** When the Charts screen opens, at most once a day, on Wi-Fi only
  (no cellular or Low Data Mode), and only if NOAA charts are installed: the same single
  request for every region, so it shows NOAA nothing about which regions this iPhone has.
  A newer date offers Update. Settings → Check for Updates turns it off.
- **Map view.** SwiftUI `Map` has no tile overlays, so the voyage chart is an `MKMapView`
  in a `UIViewRepresentable` (`VoyageChartView`): `ChartTileOverlay`, an `MKTileOverlay`
  subclass, serves tiles from the local MBTiles files (system SQLite, read-only, untrusted
  schema), and enlarges a file's deepest tile up to four zoom levels further. The route,
  waypoints and boat are drawn on top. The route dashboard uses it whenever a chart is
  installed; otherwise it keeps Apple's map. Night dims the chart.
- **Advanced.** Import MBTiles from Files (including files received by AirDrop): any
  raster MBTiles file, labelled "Imported chart" without an edition date. **Charts Only**
  (off by default) sets `canReplaceMapContent`, so MapKit draws and loads no map of its own
  under the charts; outside the charts the screen is blank.
- **No live layers.** The OpenSeaMap seamark overlay is dropped: it would fetch tiles for
  the area on screen while sailing.
- **Outside the US**, the route, navigation data and alarms all still work on Apple's
  map; there is just no chart layer unless the person imports one.
- **Labels.** NOAA says its chart display service is not suitable for navigation; every
  chart screen carries "Not for navigation" and the source and date of the charts in view
  ("NOAA chart · May 2024 · out of date"). The region picker links to NOAA's ENC User
  Agreement, which allows downloading and using the data and says copies are not
  official.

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

Charts download directly from NOAA, which sees the iPhone's IP address and which region
it downloads. Nothing is sent while sailing: no tile requests, and the update check is a
single request for every region. The download screens say so in those words, and so do
`/privacy` and docs/app-store.md. NOAA is a third party the person reaches through the
app, not data MadeGood collects; there is no MadeGood relay or server (#336). Apple's map
under the charts still loads from Apple for the area on screen, as on every map in the
app, unless Charts Only is on. Routes and waypoints stay on the device and in the
person's own encrypted sync.

## Testing

- WaterKit unit tests on Linux: GPX route round trips; cross-track error, VMC, ETA and
  arrival against worked examples (including legs across the antimeridian and near the
  poles, and zero-length legs); declination against the World Magnetic Model's published
  test values.
- A replayed fixture track that follows a planned route, with expected waypoint
  arrivals and cross-track error, for the Phase 5 exit (#127).
- iPhone UI tests with a demo route and synthetic charts the demo writes at run time
  (`-demoCharts`: two made-up regions at 10°N 30°W, no network).
- A watch UI test with glances the demo sends as the phone would (`-demoRouteGlance`): on
  the leg, off course, then the next waypoint, with a haptic for each alarm.
- On the water: an overnight passage with a route, for the Phase 5 exit.

## Tasks

Each was one pull request, in order, tracked in #124; all six are merged.

1. WaterKit: `Waypoint`, `Route`, GPX route reader and writer, `RouteFollower`,
   declination. Tests only, no UI.
2. iPhone: route storage, the planner on the SwiftUI `Map`, GPX import and export.
3. iPhone: following a route: dashboard, alarms, Live Activity, true or magnetic setting.
4. Sync: `route` and `waypoint` records in SyncKit, formats.md and the app.
5. Charts (#380): `VoyageChartView` (`MKMapView` with `MKTileOverlay`), NOAA region
   downloads from MBTiles, the update check, import and Charts Only, chart source and
   date labels, privacy texts.
6. Watch: next waypoint, as part of the watch companion (#126): the glance from the
   phone with bearing, distance, cross-track error, ETA and alarm haptics (#381).

## Still to verify

- Downloading a real region on a device: `distribution.charts.noaa.gov` didn't answer from
  the development machine on 2026-12-17 (the region list did). A third-party check in
  November 2026 got the files.
- `MKTileOverlay` memory and battery over a multi-hour passage with the screen on.
- That Charts Only stops all Apple map requests, checked with a network trace on a device.
- A download that the system suspends in the background fails and has to be started
  again; a background `URLSession` would let it finish.
- The watch glance between a real iPhone and watch: how quickly it arrives, and the alarm
  haptics on the wrist.
- Route and waypoint sync between two real iPhones, over iCloud and nearby. The recovery
  after a crash (#386) is tested only with the state a crash leaves.
