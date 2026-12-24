# File formats

MadeGood has two recording formats. Both are versioned contracts: WaterKit
(`packages/WaterKit`) is the single implementation, and the recorder app writes files
through the same types the readers use.

| Format | Used for | Leaves the device? |
|---|---|---|
| **Raw recording v3** | Research and algorithm work: every sensor stream (motion at 50 Hz, 100 Hz in earlier recordings; GPS at 1 Hz, heading at about 1 Hz), rounded well below sensor noise | Only when the user shares it (AirDrop/Files), or with an opt-in "contribute data" setting |
| **Track v1** | The stored session: GPS, heart rate, events, analysis summary | Only through the user's own end-to-end encrypted sync (docs/PLAN.md §7), or when the user shares it |

WaterKit also exports tracks as **GPX 1.1** for other apps (see [GPX export](#gpx-export)).
GPX is output only: nothing reads it back.

All values are SI: meters, seconds, m/s, m/s², rad/s, and degrees true (0–360,
clockwise from north). Convert units only for display, with WaterKit's `SpeedUnit`
(kn, km/h, mph, m/s) and `DistanceUnit` (m/km, nm, mi). They use the exact
definitions 1 nm = 1852 m, 1 mi = 1609.344 m and 1 h = 3600 s.

## Compatibility rules

- A reader rejects a version it does not know, with a clear error, rather than guessing.
- Adding an **optional** field does not change the version. Readers ignore unknown fields.
- Removing a field, renaming one, changing a unit or meaning, or making an optional
  field required bumps the version. WaterKit keeps a reader for every older version.
- Wire names (field names, sport names, event types) never change once released.
- Sampling rates and value resolution are not part of a version. Writers may record a
  stream at a different rate or round its values to a different step (see
  [Resolution](#resolution)) without a version bump, so readers must take rates from the
  timestamps and must not assume more precision than the written digits carry.

---

## Raw recording v4

A session folder, zipped for sharing. Version 4 adds monotonic timestamps to the
wall-clock streams and to clean-stop metadata. Motion retains the compact array of
14 numbers introduced in version 3. Readers still accept versions 1 through 3.
Since version 2, no recording file carries a device boot-time reading:

```
<sessionId>/
  meta.json
  gps.ndjson[.gz]
  motion.ndjson[.gz]
  hr.ndjson[.gz]
  heading.ndjson[.gz]
  events.ndjson[.gz]
  clock.ndjson[.gz]
```

- Each stream is newline-delimited JSON: one value per line (an object, or for `motion`
  an array), UTF-8, `\n` line ends.
- Each stream may be plain (`.ndjson`) or gzipped (`.ndjson.gz`), but not both.
  A gzipped stream may hold several gzip members appended one after another; the
  recorder writes one member per flush, so a crash loses at most the last flush.
- Missing stream files mean the stream was not recorded.
- Readers skip a damaged last line (a write cut off by a crash) and report it, and
  report and skip any other line that does not parse. A recording never fails to open
  because of a damaged stream.

### Clocks and timestamps

Every line has `ts`, an absolute time in Unix seconds:

| Streams | `ts` clock | Source |
|---|---|---|
| `gps`, `hr`, `heading`, `events` | Wall clock | `CLLocation.timestamp`, HealthKit sample start date, `CLHeading.timestamp`, `Date()` |
| `motion` | The session's monotonic clock | `CMLogItem.timestamp`, converted on the device (below) |
| `clock` | Both (see below) | `Date()` and the monotonic clock, read together |

The **monotonic clock** is the device's uptime clock moved onto Unix time at the session
start. The recorder reads `Date()` and `ProcessInfo.systemUptime` together when the session
starts (or goes on after a crash, "Continuing a recording" below), keeps that pair in memory
only, and writes every boot-time reading as

```
mono = startedAt + (uptime − uptime at start)
```

So it equals the wall clock at `meta.startedAt` and then advances steadily, without the
jumps a system clock correction makes. Times are stored as doubles in Unix seconds, which
resolve to about 0.24 µs at today's dates: motion samples keep their order and their
relative timing to within that, far finer than the 10 ms between samples. A sample that
rounds onto an anchor's `mono` value belongs to the segment before that anchor.

Clock anchors pair the two clocks. The start is an implicit anchor (`mono = unix =
startedAt`); the recorder appends another anchor to `clock.ndjson` every 60 s and whenever
the system clock changes. Readers convert a monotonic time with the latest anchor before it
(the first anchor for times at or before the start):

```
unix = anchor.unix + (mono - anchor.mono)
```

Version 4 writes an additional `mono` value on GPS, heart rate, heading and event rows.
For sensor rows it projects the original sensor time using the clock offset at receipt
or a preceding offset when a delayed sample belongs there. When both offsets fit a
repeated UTC reading, it uses the more recent offset. The original UTC `ts` remains available in the raw
recording. Motion already uses monotonic `ts`. Session elapsed time is
`t = mono - meta.startedAt`; the stop uses the monotonic time captured when Stop is
pressed. Versions 1–3 keep their historical wall-time replay semantics since repeated
UTC times in those recordings cannot always be resolved. Files never store `t`.

### meta.json

```json
{
  "format": "madegood-raw",
  "version": 4,
  "sessionId": "6F1C2A3E-8A5B-4C1D-9E2F-0A1B2C3D4E5F",
  "sport": "kayak",
  "startedAt": 1809165600.0,
  "endedAt": 1809169200.0,
  "endedMono": 1809169200.0,
  "device": { "kind": "watch", "model": "Watch7,5", "os": "watchOS 26.1" },
  "app": { "version": "0.1.0", "build": "1" },
  "requestedRates": { "motion": 50, "gps": 1, "heading": 1 }
}
```

| Field | Notes |
|---|---|
| `format`, `version` | `madegood-raw` and the recording version. |
| `sessionId` | Device-generated UUID, also used as the track's session ID. |
| `sport` | One of `sailing`, `windsurfing`, `motorboating`, `kayak`, `canoe`, `sup`. |
| `startedAt` | Unix time of the session start, s. |
| `endedAt` | Unix time of a clean stop. Absent if recording stopped unexpectedly. |
| `endedMono` | Absolute monotonic time of a clean stop, s (v4). |
| `device` | `kind` is `watch` or `phone`; `model` is the hardware identifier. **Never** the user-assigned device name. |
| `analysisSettings` | Optional recording-start preferences used by analysis: `autoPause` (boolean) and `planingSpeedThreshold` (m/s). Older recordings without this field use the sport defaults. |
| `requestedRates` | Requested sampling rates, Hz. Actual rates come from the data: sensors may deliver less often, and gaps are visible in `ts`. |

`meta.json` is written at the start and rewritten at a clean stop.

### Stream lines

Optional fields are left out when the sensor reported the value as invalid
(CoreLocation uses -1). JSON cannot hold NaN or infinity; recorders must drop such
values, and the line encoder rejects them.

**gps** (`CLLocation`; speed and course are the receiver's Doppler values)

```json
{"ts":1809165601.0,"lat":0.0001,"lon":0.0002,"alt":1.2,"hacc":4.0,"vacc":3.0,"spd":1.5,"spdacc":0.3,"crs":90.0,"crsacc":5.0}
```

| Field | Unit | Required |
|---|---|---|
| `ts` | Unix s | yes |
| `lat`, `lon` | degrees (WGS 84) | yes |
| `alt` | m | no |
| `hacc`, `vacc` | m (accuracy radius) | no |
| `spd`, `spdacc` | m/s | no |
| `crs`, `crsacc` | degrees true | no |

**motion** (`CMDeviceMotion`, device frame): an array of exactly 14 numbers, in this order

```json
[1809165600.01,0.12,-0.3,0.05,0,0,-9.807,0.1,0,-0.2,0,0,0,1]
```

| Position | Name | Meaning | Unit |
|---|---|---|---|
| 0 | `ts` | monotonic clock (Unix) | s |
| 1–3 | `ax ay az` | user acceleration (gravity removed) | m/s² (CoreMotion's g × 9.80665) |
| 4–6 | `gx gy gz` | gravity | m/s² (g × 9.80665) |
| 7–9 | `rx ry rz` | rotation rate | rad/s |
| 10–13 | `qx qy qz qw` | attitude quaternion | unitless |

Motion is about 100 lines a second and almost all of a recording; leaving out the keys
makes it about a sixth smaller compressed, with the same numbers. A line with more or fewer values, or a value that is not a
number, is skipped like any damaged line. Versions 1 and 2 write each line as an object
keyed by the names above (`{"ts":…,"ax":…,…,"qw":…}`); WaterKit reads either shape.

**hr** (HealthKit heart-rate samples): `{"ts":1809165603.0,"bpm":99}`, where `ts` is the sample's start date.

**heading** (`CLHeading`): `{"ts":…,"mag":10.0,"true":12.0,"acc":5.0}`. All values are in
degrees. `true` is left out when no location is available. The recorder writes at most one
line per second (about 1 Hz), although CoreLocation reports heading about 50 times a second.
Earlier recordings hold every report.

**events**: `{"ts":…,"type":"mark","data":{…}}`. Types: `start`, `stop`, `pause`,
`resume`, `mark`, `lap`, `mob`, plus analysis types such as `tack` and `gybe`. Unknown
types are kept as they are. `data` is optional and free-form.

`linePing` records one end of a race start line pinged during the countdown
(docs/metrics.md, "Start line"). The countdown is before the session, so the recorder
writes the line in use at the `start` event's `ts`, one event per pinged end:
`{"ts":…,"type":"linePing","data":{"end":"pin","lat":…,"lon":…,"fixes":3,"hacc":4.0,"age":42.5}}`.
`end` is `pin` or `boat`; `fixes` the fixes averaged; `hacc` their mean accuracy (m,
optional); `age` the seconds from the ping to the event (the ping was at `ts - age`).
It holds positions, so it is not part of published recordings.

`markPing` records the sailing windward mark pinged on the watch (docs/metrics.md,
"Windward mark and laylines"), written when the ping's averaging finishes:
`{"ts":…,"type":"markPing","data":{"lat":…,"lon":…,"fixes":3,"hacc":4.0}}`. `fixes` and
`hacc` are as for `linePing`; the press was a few seconds before `ts` (the averaging runs
2 s past it). A `fixes` that is not a whole number from 0 to 2³¹ − 1 reads as 0, here and in
`linePing`. A `markPing` without `data` means the mark was cleared. The mark in force at any time is the
latest `markPing` before it. A failed ping writes nothing. It holds a position, so like
`linePing` it is not part of published recordings. Older readers keep it as
an unknown type, so the format version is unchanged.

**clock**: `{"unix":1809165660.5,"mono":1809165660.0}` (here the wall clock is 0.5 s
ahead of the monotonic clock 60 s in).

### Resolution

Writers round motion and heading values to these steps (`RawFormat.Resolution`). Each step
is far below the sensor's noise, so analysis of a written recording differs from the live
readings by no more than noise would, and short numbers keep a recording about a third of
its unrounded size. Rounding divides by an exact power of ten,
so a value prints as its short decimal (`0.079`, not `0.07900000000000001`).

| Stream | Fields | Step | Sensor, for comparison |
|---|---|---|---|
| motion | `ax ay az`, `gx gy gz` | 0.001 m/s² | noise 0.04–0.19 m/s² (acceleration), 0.002–0.004 m/s² (gravity) |
| motion | `rx ry rz` | 0.0001 rad/s | noise 0.01–0.04 rad/s |
| motion | `qx qy qz qw` | 0.00001 | noise 1–2e-4 |
| heading | `mag`, `true` | 0.1° | accuracy typically about 10° |

Timestamps (`ts`, and `unix`/`mono` in `clock`) are written exactly: readers place motion
samples relative to clock anchors and fixes relative to pause events, and a rounded time
could move a reading across either. Accuracy fields (`hacc`, `vacc`, `spdacc`, `crsacc`,
heading `acc`) and every `gps` value are written as
reported, never rounded: analysis accepts or rejects readings by comparing them with
thresholds (for example `hacc` at most 25 m), and rounding must not change that decision.
`hr`, `events` and `clock` values are written as reported. Anonymized copies are written
with the same steps. Converting a version 1 recording changes only its clocks: every value
keeps the precision it was recorded with. Earlier recordings hold every
value at full double precision. Both are valid version 2; readers must not assume either
precision. Version 3 uses the same steps.

### Continuing a recording

When the watch or iPhone app crashes or is terminated during a session it records itself and
HealthKit still runs its workout, the relaunched app goes on with the same recording (#315,
#423): the same folder, `sessionId`, `meta.json` and version, appended to. No field or version
is needed for it, and readers do nothing special. `RecordingContinuation` in WaterKit is the
reference. A recording with no workout (Health access refused, or no Health data on the device)
is not continued: it stays an interrupted recording, without `endedAt`.

- **Torn writes.** A gzip member cut off by the crash is removed from the end of its stream,
  and the complete lines it held are written again as a new member. Without that, a reader
  would stop there and miss everything after it. The repaired stream is made in a copy
  beside the original (`.repair-<stream file>`) that then takes its place in one step, so a
  second crash or a full disk leaves the original whole. The copy is never part of the
  recording, and one left behind is removed at the next launch. What was not flushed (up to
  5 s) is lost. A stream damaged before its last member is left alone and the recording is
  not continued.
- **The clock.** The monotonic clock goes on from the recording's own last pair of times
  (the latest clock anchor, or the start): `mono` advances by the wall time that passed since,
  so a reboot, which restarts the uptime clock, does not matter. It never goes back before
  anything recorded. The recorder then writes a clock anchor. A wall clock corrected while
  the app was down makes the gap longer or shorter by the correction.
- **The gap.** The time the app was down is written as a `pause` just after the last thing
  recorded and a `resume` when recording goes on, both with `"data": {"interrupted": true}`.
  Every reader leaves paused time out, so the gap adds no distance, moving time or strokes,
  but it counts in elapsed time. When the session was already paused, no second `pause` is
  written, and it goes on paused with no `resume`. When HealthKit says the session is paused
  and the recording does not (a tap lost with the last flush), only the `pause` is written.
  The events are saved first and the clock anchor after them, before anything else is
  recorded. If they can't be, or HealthKit ends the workout meanwhile, they are taken back
  and the recording is not continued. If even that fails, the recording still opens: it ends
  with the gap, so its elapsed time runs to the relaunch, and nothing else changes.

While a device records, the recording's folder also holds `.live-session.json`: the turnaround
alert's budget and answers, whether a safety alert has fired, and how often the session was
recovered. It is local bookkeeping, not part of the raw format: it is never sent, synced or
exported, and it is removed when the recording stops. An iPhone recording with no workout has
none.

### Which version a device writes

The iPhone writes version 4. A watch writes the newest version its paired iPhone
advertises in `rawVersions` at recording start. Before it receives an application
context with a writable version, the watch writes version 2. Version 3 retains the
same motion array representation as version 4 and omits the new monotonic fields.

The watch sends a recording only when its `meta.json` names a version the iPhone app says it
reads; one whose version it cannot read stays on the watch until the iPhone app is updated.
An iPhone never acknowledges a recording whose version it cannot read, so the watch keeps
its copy.

### Raw recording v3

Identical to version 4 except that `meta.json` has `"version": 3`, there is no
`endedMono`, and only the motion and clock streams record monotonic timestamps.

### Raw recording v2

Written before version 3, and by a watch whose iPhone app does not read version 3 yet.
Identical to version 3 except that `meta.json` has `"version": 2` and each `motion` line is
an object keyed by the field names:

```json
{"ax":0.12,"ay":-0.3,"az":0.05,"gx":0,"gy":0,"gz":-9.807,"qw":1,"qx":0,"qy":0,"qz":0,"rx":0.1,"ry":0,"rz":-0.2,"ts":1809165600.01}
```

Shared and exported as it is: version 2 holds no device-uptime reading.

### Raw recording v1

Recordings made before version 2. Readers convert them on reading, and the iPhone converts
one before sharing it (`RawFormatConversion`, streamed and cached per target version and
revision) and before device sync sends it (#371), so a shared or synced raw recording is
always version 2 or later and holds only the
recording's own files: a version 1 recording is converted to version 3, with every value as
recorded. A conversion that hits anything but a truncated or damaged last gzip member (a
read error, a stream that is not gzip, the inflate limit) fails and leaves nothing behind.
Version 1 differs from version 2 only in its clocks:

- `meta.json` has `"version": 1` and `"clock": {"unix": …, "uptime": …}`, the wall clock and
  the device uptime (seconds since boot) read together at the start.
- `motion` `ts` is device uptime, s (`CMLogItem.timestamp`, unconverted).
- `clock` lines are `{"unix": …, "uptime": …}`.

Readers put them on the monotonic clock with the `meta.json` anchor,
`mono = clock.unix + (uptime − clock.uptime)`, and then read them as version 2.

---

## Track v1

Gzipped JSON (`track.json.gz`), column-oriented. The iPhone writes it into a finished
recording's folder, next to the raw streams, when it first analyzes the session, and
rewrites it when the analysis changes. Times are `t`, seconds since
`startedAt`.

```json
{
  "v": 1,
  "sessionId": "6f1c2a3e-8a5b-4c1d-9e2f-0a1b2c3d4e5f",
  "sport": "sailing",
  "startedAt": "2027-05-01T10:00:00.000Z",
  "gps": { "t": [0, 1], "lat": [0.0001, 0.00011], "lon": [0.0002, 0.0002],
           "spd": [2.5, null], "crs": [10.0, null], "hacc": [4.0, 3.5] },
  "hr": { "t": [0.5], "bpm": [92] },
  "events": [ { "t": 1.2, "type": "tack", "data": { "durationS": 8.1, "resolved": true, "auto": true } } ],
  "summary": { },
  "analyzerVersion": "1.0.0"
}
```

| Field | Notes |
|---|---|
| `v` | `1`. |
| `sessionId` | Lowercase UUID. |
| `startedAt` | ISO 8601 UTC. Writers include milliseconds; readers accept either form. |
| `gps` | Required columns `t lat lon spd crs hacc`; optional columns `alt spdacc crsacc` appear only when at least one value exists. Every column has the same length. `null` marks an invalid value. |
| `hr` | Columns `t bpm`. |
| `gps.replaySegment` | Optional column aligned by index to recorded GPS. `null` means the analyzer rejected or did not use the fix. Integers identify continuous route segments in time order. A change of segment breaks the route before that fix. |
| `gps.replaySpd` | Optional column paired with `replaySegment`. Speed evidence used by replay, m/s, rounded as `spd` is. `null` leaves speed unavailable. |
| `analysisSettings` | Optional recording-start analysis preferences, as in raw metadata. |
| `events` | As in the raw format, with `t` in place of `ts`. |
| `summary` | The sport's analysis summary (defined per sport in `docs/metrics.md`). Optional. |
| `analyzerVersion` | Version of the analyzer that wrote `summary` and analysis events. Optional. |

Writers round values to keep files small. The raw recording keeps GPS at recording
precision (see [Resolution](#resolution)). The saved summary and replay projection
capture the results of that analysis. Diagnostic analysis of a track v1 file in
`waterkit-replay` uses the rounded readings and can differ from those results.

| Column | Step |
|---|---|
| `t` | 0.001 s |
| `lat`, `lon` | 1e-7° (about 1 cm) |
| `spd`, `spdacc` | 0.01 m/s |
| `crs`, `crsacc`, `hacc`, `alt` | 0.1 |
| `bpm` | 0.1 |

Raw motion data is not part of a track.

Generated sailing maneuvers use `tack` and `gybe` with `durationS` (seconds),
`speedLossPct` (percent), `angleDeg` (degrees), `resolved` (whether the wind side is
known) and `auto: true` so replay can regenerate them. With an unknown wind side, the
type identifies the crossing relative to the assumed axis and readers show “Tack or
gybe.” Older tracks may omit these data keys and the sailing summary.

## GPX export

`GPXWriter` turns a track into a GPX 1.1 document (UTF-8). `waterkit-replay <path> --gpx
<out.gpx>` does the same from the command line, for a raw recording or a track file.

```xml
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="MadeGood" xmlns="http://www.topografix.com/GPX/1/1"
     xmlns:gpxtpx="http://www.garmin.com/xmlschemas/TrackPointExtension/v2" …>
  <metadata>
    <name>Sailing</name>
    <time>2000-01-01T12:00:00.000Z</time>
  </metadata>
  <trk>
    <name>Sailing</name>
    <type>sailing</type>
    <trkseg>
      <trkpt lat="10.00001" lon="-30"><ele>1.2</ele><time>2000-01-01T12:00:01.000Z</time><extensions><gpxtpx:TrackPointExtension><gpxtpx:speed>2.5</gpxtpx:speed><gpxtpx:course>45</gpxtpx:course></gpxtpx:TrackPointExtension></extensions></trkpt>
    </trkseg>
  </trk>
</gpx>
```

| Element | Content |
|---|---|
| `gpx/@creator` | `MadeGood`. |
| `metadata/name`, `trk/name` | The sport's name (`Sailing`, `Windsurfing`, `Motorboating`, `Kayak`, `Canoe`, `Stand-up paddle`), or a name the caller passes. |
| `metadata/time` | `startedAt`. |
| `trk/type` | The sport's wire name (`sailing`, `kayak`, …). |
| `trkpt/@lat`, `@lon` | Degrees (WGS 84), up to 7 decimals. |
| `ele` | Altitude, m, 1 decimal. Left out when the fix has none. |
| `time` | `startedAt + t`, ISO 8601 UTC with milliseconds. |
| `extensions/gpxtpx:TrackPointExtension` | Garmin's [TrackPointExtension v2](https://www8.garmin.com/xmlschemas/TrackPointExtensionv2.xsd) (`http://www.garmin.com/xmlschemas/TrackPointExtension/v2`), which Strava, Garmin Connect, GPXSee and most other readers understand. `gpxtpx:speed` is the receiver's Doppler speed in m/s (2 decimals); `gpxtpx:course` is the Doppler course in degrees true (1 decimal, 0 ≤ course < 360). Each is left out when invalid, and the block is left out when both are. |

Rules:

- **One track.** Every session is one `<trk>`. Heart rate, events and the analysis
  summary are not exported.
- **Time order.** Fixes are written sorted by `t`; fixes with the same `t` keep their
  stored order. Tracks may be stored out of order, so writers must not assume they are.
- **Replay GPS.** App and CLI session exports use the analyzer's accepted positions and
  Doppler speeds. A new `<trkseg>` starts at each replay route break (GPS recovery
  anchor, gap over **5 s**, resume following a pause, or a trim cut), or at a shared
  track's privacy gap. Fixes recorded while paused stay in the segment before the resume.
- **Tracks without a projection.** Direct calls to `GPXWriter` with an unprocessed
  track skip invalid times and coordinates and use the original 30 s gap threshold and
  pause/resume rule. The app and replay CLI can build a projection from the recording.
- **Text** (names, the creator) is XML-escaped (`& < > " '`), and characters XML 1.0
  does not allow are dropped. Numbers use `.` as the decimal separator and never an
  exponent.
- A track with no valid fixes is written as a `<trk>` with no segments.

---

## GPX routes

Routes leave and enter the app as GPX 1.1 (`GPXRouteWriter`, `GPXRouteReader` in WaterKit,
`Routes/GPXRoutes.swift`). Not for navigation. On the iPhone, routes and waypoints are
otherwise stored as in "Route library (iPhone)" and synced as in "Route and waypoint
records".

```xml
<?xml version="1.0" encoding="UTF-8"?>
<gpx version="1.1" creator="MadeGood" xmlns="http://www.topografix.com/GPX/1/1" …>
  <metadata>
    <name>Harbor run</name>
  </metadata>
  <rte>
    <name>Harbor run</name>
    <rtept lat="10.1234567" lon="-30"><name>Entrance</name></rtept>
    <rtept lat="10.2" lon="-30.1"></rtept>
  </rte>
</gpx>
```

**Export.** One `<rte>` with the route's name (also in `metadata/name`; both left out when
it is empty) and a `<rtept>` per waypoint in order, with its name when it has one.
Coordinates as in "GPX export" (WGS 84, up to 7 decimals, `.` separator, no exponent,
180° written as −180). Text is escaped as there. Arrival radii and IDs are not exported.

**Import.** The file is untrusted:

- At most **10 MiB** and **10 000** points (`<rtept>` and `<wpt>` together).
- UTF-8 only: a file with a NUL byte (UTF-16 and UTF-32 put one in every ASCII
  character), invalid UTF-8, or an XML declaration naming any encoding but UTF-8 or
  US-ASCII is refused, so the check below sees what the parser would.
- A document type declaration (`<!DOCTYPE`, any case) in the prolog, before the root
  element, is refused before parsing, so no entity is ever expanded; should one reach the
  parser anyway, its first entity declaration stops it. External entities are never
  resolved. The same text later in the file (a name, CDATA) is only text.
- The root must be `gpx` in the GPX 1.1 or 1.0 namespace. Each top-level `<rte>` with at
  least one `<rtept>` becomes a route, and each top-level `<wpt>` a waypoint. Tracks, route
  points outside a route and waypoints inside one are ignored.
- Only positions and names are read: `name` directly inside `rte`, `rtept` or `wpt`.
  Everything else (`desc`, `sym`, extensions, other namespaces) is ignored.
- `lat` and `lon` must be plain decimal numbers (digits, sign, `.`, exponent), finite, with
  |lat| ≤ 90 and |lon| ≤ 180. One point without a valid position fails the whole import,
  so a route never loses a point quietly.
- Names become one line of plain text: line breaks and tabs turn into spaces, other
  control and format characters (bidirectional overrides among them, the zero-width joiner
  kept for emoji) are removed, white space is trimmed, and at most 100 characters are kept.
- Every imported waypoint gets a new ID and the default arrival radius (100 m). A file with
  no routes and no waypoints is refused.

## Voyage export

A voyage's log leaves the iPhone as CSV, and its track as GPX 1.1 (`VoyageExport` in
WaterKit), through the share sheet (docs/voyage-log.md, "Export"). Both are output only:
nothing reads them back. The log as PDF is drawn by the app and is not a format.

**Log CSV.** RFC 4180, UTF-8 without a byte-order mark, CRLF line ends. A header row,
then one row per entry, oldest first. A cell with a comma, a quote or a line break is
quoted, with quotes doubled. An empty cell is a value the entry doesn't have. Numbers as
in "GPX export" (`.` separator, no exponent, trailing zeros trimmed).

| Column | Value |
|---|---|
| `time_utc` | ISO 8601, UTC, milliseconds |
| `latitude`, `longitude` | The entry's position, degrees, up to 7 decimals |
| `kind` | The one-tap or hourly kind's wire name (`engineOn`, `reef`, `hourly`, …) |
| `note`, `transcript` | Free text |
| `wind_speed_m_s`, `wind_beaufort` | m/s; the force when given as one (then the speed is its midpoint) |
| `wind_direction_deg_true`, `course_deg_true` | Degrees true |
| `barometer_pa` | Pascals |
| `sails`, `reefs` | Text; a whole number |
| `engine` | `on` or `off` |
| `speed_m_s` | Boat speed, m/s |
| `sea_state_douglas` | Douglas code, 1 (calm) to 9 |
| `unconfirmed` | The fields read from speech and not confirmed, wire names separated by spaces |

A free-text cell (`note`, `transcript`, `sails`) that starts with `=`, `+`, `-`, `@`, a tab
or a carriage return gets a leading `'`, so a spreadsheet never runs it as a formula.

**Voyage GPX.** Written as in "GPX export", with these differences:

- `metadata/name` is the voyage's name; `metadata/time` its first leg's start (left out
  with no legs and no entries).
- A `<wpt>` for each log entry with a valid position, oldest first: the entry's position
  and time, the one-tap kind or the note's first line (at most 60 characters, else "Log
  entry") as `name`, and the note as `desc`.
- A `<trk>` per leg, named "Leg 1", "Leg 2", …, with the leg's saved fixes in time order.
  A capture gap starts a new `<trkseg>`. Doppler speed and course are in the
  TrackPointExtension block. A leg with no valid fixes is a `<trk>` with no segments.

## Local trim metadata

The trim store keeps one JSON file per session, named `<lowercase-session-id>.json`
in an app-owned directory outside the recording folders. A beginning/end trim uses
`{"version":1,"start":1.25,"end":5.5}`. An edit with interior cuts uses
`{"version":2,"keptSpans":[{"start":1.25,"end":5.5},{"start":7,"end":10}]}`.
Spans are ordered, strictly disjoint and positive in duration. Bounds are inclusive
and use seconds from the original recording start, so a fix or event exactly at
either cut boundary is retained. The store atomically replaces the file when an
edit changes. Restore Original removes it. The edit metadata stays on the device
outside the raw and track-v1 files.

The selected track's start date shifts by the lower bound. Its GPS, heart rate
and events use that shifted origin. Replay keeps the removed intervals visible on
this clock and skips them during playback. Total time sums the lengths of the
retained spans. GPS filtering, speed windows, lap ranges and interpolation start
afresh after each cut. Analysis carries forward an active manual pause from the
source clock and recalculates auto-pause and auto-laps from the retained samples.
Off-water proposals use the original recording clock. An accepted proposal
uses the same inclusive kept-span bounds as a manual cut.

Selected GPX writes each fix's timestamp from the original recording clock and
begins a new track segment after a cut regardless of GPS gap length. The track's
`extensions` contains one `mg:removedInterval` in namespace
`urn:madegood:gpx:edit:1` for every cut. Its `start` and `end` attributes are
numeric seconds from the GPX metadata start time. Readers that ignore the
extension still see separate track segments.

## Local session details

A session's user-entered name, notes and wind direction live in one JSON file per session, named
`<lowercase-session-id>.json` in an app-owned `SessionDetails` directory beside the
trims, outside the recording folders:
`{"name":"Evening race","notes":"Gusty at the mark.","version":1,"windFromDegreesTrue":270}`.

- `version` is required; a reader rejects a version it does not know and leaves the
  file untouched, and the app doesn't let the user edit until it can read it.
- `name` and `notes` are optional strings; an absent or empty one means none. The
  writer omits empty ones and removes the file when it has no saved details.
- `windFromDegreesTrue` is optional and holds a wind-from direction in degrees true
  from 0 to 360. An absent or invalid value leaves the direction to the sailing analysis.
- A name is one line without surrounding white space, at most 100 characters; notes
  have no leading or trailing white space and hold at most 10,000 characters. Readers
  apply the same rules to what they read.

The file stays on the device. It is not part of the raw recording, track v1 or
raw-recording shares. Sailing analysis uses the saved direction and
includes it in the resulting track and summary. A GPX export uses the name, when there is one,
for its `<metadata>` and `<trk>` names in place of the sport's. Deleting a session
keeps its file while the session is in Recently Deleted; it is removed when the session
is deleted for good.

## Recently Deleted (iPhone)

Deleting a session on the iPhone moves its recording folder to an app-owned
`RecentlyDeleted` directory in Application Support (not Documents, so the Files app
never lists it). Each deleted recording gets its own folder,
`RecentlyDeleted/<random-uuid>/`, holding:

- `info.json`: `{"version":1,"folder":"<recording folder name>","deletedAt":<seconds since 1970>}`,
  written before the recording moves in.
- `recording/`: the recording folder, moved whole and unchanged.

Recovering moves `recording/` back to `Recordings/<folder>` unless History already has
that folder. A recording is deleted for good 30 days after `deletedAt`, or sooner when
the user chooses; its name, notes and trim go with it unless another copy of the
session still uses them. A folder with an unknown `version` is left alone. Deleted
recordings are not exported.

## Voyage library (iPhone)

Voyages exist in builds with `MADEGOOD_VOYAGES` (Debug, and Release since TestFlight 1.1; docs/releasing.md). WaterKit's `VoyageStore`
keeps them in an app-owned `Voyages` directory in Application Support, excluded from
backup: an `index.json` with every voyage and leg, and one newline-delimited position
journal per leg, `<lowercase-leg-id>.ndjson`. The index is replaced atomically.

```json
{"version":2,"voyages":[{"id":"…","name":"Synthetic passage",
  "legs":[{"id":"…","startedAt":100,"endedAt":200}],
  "log":[{"id":"…","time":150,"text":"Saw dolphins","transcript":"Wind 15 knots from southwest. Barometer 1012. Saw dolphins",
    "fields":{"windSpeed":7.7167,"windDirection":225,"barometer":101200},
    "unconfirmed":["barometer","windDirection","windSpeed"]}]}]}
```

- **Version 1** has voyages and legs. **Version 2** (#292) adds each voyage's optional
  `log`, oldest first. **Version 3** (#122) adds a log entry's optional `kind`. The reader
  accepts all three and rejects any other version. A voyage without a `log` (every voyage
  in version 1) has no entries.
- The writer writes the lowest version that holds the library: 1 while no voyage has a
  log entry, 2 once one does, and 3 once an entry has a `kind`. The bumps are needed
  although the fields are optional: a reader of an earlier version that ignored them
  would drop them the next time it rewrote the index.
- A log entry has `id` (UUID), `time` (Unix seconds), `text` (the free-text note, may be
  empty) and `fields`, plus optional `position` (the active leg's last saved position, as in
  the journal: `timestamp`, `latitude`, `longitude`, `horizontalAccuracy`, `speed`, `course`),
  `transcript` (the raw on-device transcript of a spoken entry, never edited) and
  `unconfirmed` (sorted field names read from a spoken entry that the user has not
  confirmed: `windSpeed`, `windDirection`, `barometer`, `sails`, `reefs`, `engine`,
  `course`, `speed`, `seaState`, `note`). The iPhone app makes the user confirm, edit or
  clear each of these before it saves, so it doesn't write `unconfirmed` today. Readers
  still show any marks it holds as unconfirmed.
- `kind` (version 3) is the event of a one-tap or automatic entry: `engineOn`,
  `engineOff`, `reef`, `shakeOutReef`, `sailChange`, `waypointPassed`, `watchChange`, or
  `hourly` for the automatic hourly entry. Typed and spoken entries have none. An entry
  with a `kind` is saved even with an empty note and no readings
  ([voyage-log.md](voyage-log.md#one-tap-and-hourly-entries)).
- Every `fields` value is optional and SI: `windSpeed` and `speed` in m/s, `windDirection`
  (where the wind blows from) and `course` in degrees true from 0 to 360, `barometer` in
  pascals, `reefs` as a count (0 is a full main), `engineOn` as a boolean, `sails` as
  words, and `seaState` as a Douglas name (`calm` for codes 0 and 1, `smooth`, `slight`,
  `moderate`, `rough`, `veryRough`, `high`, `veryHigh`, `phenomenal`).
- `windBeaufort` (0 to 12) records that the wind was given as a Beaufort force. `windSpeed`
  is then the midpoint of that force's WMO range, an approximate converted value; force 12
  uses its lower bound, 32.7 m/s.

A voyage whose legs start and end by themselves (#216, docs/voyage-recording.md) is kept
in `auto-legs.json`, beside the index, replaced atomically and removed when the feature
is turned off:

```json
{"departed":false,"mooring":{"latitude":10,"longitude":-30},"version":1,"voyageID":"…"}
```

- **Version 1.** `voyageID` names a voyage in the index; `departed` is whether the boat
  has left (an arrival is watched for); `mooring` (degrees, optional) is where it lies
  while moored. A file of another version, one that can't be read, or one naming a
  voyage the index doesn't have is ignored: legs then start and end by hand, and nothing
  recorded is lost.

The library stays on the device. Log entries are not part of track v1. How spoken
entries are read is in
[voyage-log.md](voyage-log.md).

## Route library (iPhone)

Routes and waypoints are planned in builds with Voyages (a build without them keeps the
ones device sync brings, without showing them). WaterKit's `RouteStore`
(`Routes/RouteStore.swift`) keeps them in one `routes.json` in an app-owned `Routes`
directory in Application Support, beside `Voyages` and, like it, excluded from backup. The
file is replaced atomically on every change. Not for navigation.

```json
{"routes":[{"created":1000,"id":"…","modified":2000,"name":"Harbor run","waypointIDs":["…"]}],
 "version":1,
 "waypoints":[{"arrivalRadius":100,"id":"…","latitude":10,"longitude":-30,"name":"WP1"}]}
```

- **Version 1.** The reader refuses any other version, and a file that is not a version 1
  library: a waypoint with an invalid position or arrival radius, a duplicate route or
  waypoint ID, a route naming a waypoint the file doesn't have, or a route over the
  waypoint limit.
- IDs are UUID strings (uppercase as written). `created` and `modified` are Unix seconds.
  Positions are WGS 84 degrees (the app writes longitudes in [−180, 180));
  `arrivalRadius` is in metres and positive.
- Routes are newest first; `waypointIDs` is a route's order, and a waypoint may be in
  several routes. An edit that leaves a waypoint unused removes it. With device sync, a
  waypoint can be in the file before its route arrives, and stays until its route or its
  own deletion does ([Route and waypoint records](#route-and-waypoint-records)).
- A route has at most 1 000 waypoints. Names are one line of plain text, cleaned as GPX
  import cleans them; an empty route name becomes "Route" and a number, and a new
  waypoint is named "WP" and the next number above every "WP" name in the library
  (or, when that number would overflow, the first number no "WP" name uses).
- A GPX import ("GPX routes") adds each route with new waypoints, new IDs and longitudes
  wrapped as above, so the same file can be imported twice. A file of only `<wpt>` becomes
  one route through them in file order; when a file has routes, its separate `<wpt>` are
  not imported, as the library keeps no waypoint outside a route.

The library stays on the device. Routes leave it only as a GPX file the user shares
("GPX routes"); syncing them is a later task (docs/voyage-navigation.md).

---

## Boundary pack v1

WaterKit's local off-water prototype reads a bounded synthetic `.mgwb` file. The first line is
`MGWB ` followed by eight lowercase hex digits and LF. The digits encode zlib-compatible
CRC-32 of the exact remaining bytes, including any final newline. The remainder is UTF-8 JSON.
The importer validates the entire file before offering evidence. CRC-32 covers accidental
corruption. The provenance fields are producer declarations.

- `manifest` requires `formatVersion: 1`, a nonempty `packID`, positive integer `revision`,
  a `provenance` object and finite nonnegative `uncertaintyMeters`. Provenance requires
  `kind: "synthetic"`, plus nonempty `source`, `revision` and `license` strings.
- `coverage` is the verified rectangle, with integer `westE6`, `eastE6`, `southE6`, `northE6`
  bounds in WGS84 microdegrees. Each span is at most one degree and greater than zero. The
  rectangle excludes the antimeridian and stays within 80 degrees of the equator.
- `coastalWater`, `inlandWater`, `docks`, `bridges` and `unverified` are required polygon arrays.
  Each polygon has an `outer` ring and a `holes` array. Vertices are `[longitudeE6, latitudeE6]`
  and edges are straight in these coordinates. Closure is implicit. Rings are simple, with
  unique vertices and no consecutive collinear triples. Holes are strictly inside the outer
  ring and disjoint from one another. All vertices lie within the coverage rectangle. Water is
  the union of its two layers outside masks and unverified areas.
- Limits are 256 KiB per file, 256 vertices per polygon including holes, and 4096 vertices total.

Clearance uses a distance floor of 110,000 m per degree of latitude and 110,000 m times the
cosine of the maximum absolute latitude of the rectangle per degree of longitude. For paths
inside coverage, these scales bound the WGS84 metric from below. Paths leaving the rectangle
must first reach its edge, which also caps the reported distance. The adapter also caps clearance
by every polygon ring, including internal seams and holes, then subtracts the combined source,
processing and quantization uncertainty and one millimeter for floating-point roundoff. Fixes
in or within that allowance of masks or water edges yield ambiguous evidence. Unverified areas
and the exterior and uncertainty band of coverage yield unknown, including where another layer
offers evidence. See the [local validation commands](off-water-suggestions.md#local-boundary-pack-prototype).

---

## Settings sync snapshot

The phone and watch apps send each other their per-sport settings as a flat dictionary
(the WatchConnectivity application context, of which only the latest is delivered),
built and applied by WaterKit's `SettingsSync`. Every snapshot is the sender's full
state, so a skipped one loses nothing.

Each per-sport key (`settings.<field>.<sport>`) has its own last-writer-wins stamp,
stored on the device in `settings.stamps`: a dictionary from key to `[revision, device]`.
The revision is a hybrid logical clock in milliseconds (`max(now, highest seen + 1)`);
stamps compare by revision, then device ID. A local edit stamps only the keys whose
values change. A return to the default removes the value and keeps a new stamp, so
"absent with a stamp" means "set to the default".

A snapshot carries:

- every stored per-sport value (values equal to their default are not stored),
- `settings.stamps`, the stamps of every key the sender has stamped,
- `settings.revision` and `settings.revisionDevice`: the newest stamp, for builds before
  per-setting versions.

Applying a snapshot takes each key whose stamp is newer than the local one (value or
default) and keeps every other key, including keys the snapshot has no stamp for. The
receiver sends its own snapshot back when it holds a key newer than the one received, or
one the sender has no stamp for; once both hold the same stamps nothing more is sent.

### Builds before per-setting versions

Those builds send only values and `settings.revision`/`settings.revisionDevice`, and
apply a snapshot with a newer (revision, device) by writing every key they know. A
snapshot without `settings.stamps` is read as stamping, with its revision, the first
per-sport fields (`speedUnit`, `distanceUnit`, `firstScreen`, `autoPause`, `saveWorkout`,
`distanceAlert`, `countdown`, `hidden`) of every sport plus any per-sport key it carries.
Because such a build takes the whole state of any newer snapshot, its snapshot wins its
keys only when it is newer than every stamp on the receiver; otherwise the receiver
answers with its own state and both end the same. On first launch of a build with
per-setting versions, every stored value gets the stored revision as its stamp (values
from before revisions get a new one). Settings at their default get no stamp: "never
written" loses to any stamp, so when both devices migrate, one's defaults never erase
the other's explicit values.

Each device lets a sport be hidden only while another stays visible, but crossing edits
can still hide every sport. When applying a snapshot leaves every sport hidden, the
receiver shows again the sport whose hide has the oldest stamp (no stamp counts as
oldest; ties follow the usual sport order) as a new local edit, and replies. Both devices
hold the same stamps by then, so both pick the same sport.

Limits while one device runs an older build:

- Sync between the two is whole-snapshot last-writer-wins for the keys the older build
  knows, as before: concurrent edits of different settings can lose the older one.
- A build that knows the Action button (#58) or the fuel estimate (#60) does not store a
  reset of such a key to its default, so its snapshot omits it, which looks the same as
  not knowing the key. The receiver keeps its value and the reset does not propagate.
  No value is lost, and only those builds are affected. A later edit of any other
  setting on the newer device sends a newer snapshot revision, so the older device takes
  the newer device's value back and the reset is undone there too. This affects only
  mixed builds and ends once both devices run a build with per-setting versions.

### Personal records

The iPhone's application context also carries `personalRecords` (docs/metrics.md,
"Personal records"), for the watch's new record alert. It is optional: an iPhone
without records, a demo launch, or a build before #249 sends none, and a watch that
gets none keeps the copy it has. It is not part of `SettingsSync` and has no stamps:
the iPhone is its only writer, and the latest one wins.

| Key | Value |
|---|---|
| `version` | `1`. A reader drops a snapshot with any other version: no records rather than misread ones. |
| `records` | Sport raw value (`kayak`, `windsurfing`, ...) → kind → value, SI (s for times and paddling distances, m, m/s). Kinds: `movingTime`, `distance`, `paddle500m`, `paddle1km`, `paddle5km`, `speed2s`, `speed10s`, `speed5x10s`, `speed100m`, `speed500m`, `speedNauticalMile`, `speed1h`, `alpha500`, `upwindVMG`. |
| `recent` | IDs (UUID strings) of sessions started within 30 days of `computedAt` that `records` includes; at most 300, the newest. |
| `computedAt` | Unix time, s. |

Readers skip sports, kinds and IDs they don't know and values that are not finite and
positive, so a newer iPhone can add kinds without a version bump. Kind names never
change meaning; a change of definition or unit needs a new kind or a new version.

---

## Sync envelope v1

Device sync ([PLAN.md §7](PLAN.md#7-device-sync-336)) moves records between the user's
own devices only as sealed envelopes. `packages/SyncKit` is the single implementation;
it uses CryptoKit on Apple platforms and swift-crypto on Linux, and its tests open a fixed
envelope so both stay byte-compatible.

**Keys.** One random 256-bit sync key per person. HKDF-SHA256 (salt `MadeGood sync v1`,
info `madegood.sync.v1.<use>`, 32 bytes) derives one key per use: `seal`, `name`,
`key-check`, `nearby-psk` and `fingerprint`. The first 16 bytes of `fingerprint` are the
**key ID**; bytes 16–27 make the 24-digit fingerprint shown when pairing (two 48-bit
big-endian halves, each mod 10¹², as 12 digits).

**Record IDs** are `<kind>/<uuid>` with a lowercase UUID, or a bare kind for singletons:
`session.recording`, `session.trim`, `session.details`, `voyage`, `voyage.log`,
`leg.journal`, `settings`, `route`, `waypoint`. The **opaque name** a transport stores a record under is
HMAC-SHA256 under the `name` key of `madegood.sync.v1.name` followed by the record ID, as
64 lowercase hex characters.

**Stamps** are `[revision, device]`: a hybrid-logical-clock revision in milliseconds (0
through 253402300799999, the end of the year 9999) and the device's random ID (1–255
UTF-8 bytes), compared by revision, then device, as in the
[settings sync snapshot](#settings-sync-snapshot), with two differences: another device's
stamp moves a device's clock at most one day past its wall clock (whose own revisions
stay a day under the limit), and a local change to a record is stamped after the newest
stamp the device has seen for that record, applied or not. A record whose stamp is at the
limit itself (only a device holding the sync key could make one) can no longer be changed
in a way that syncs: a change would need a later revision than envelopes can carry, so
sealing it fails with an error instead. So a far-future stamp affects only
the record that carries it. The newest stamp wins per record; a
tombstone is a version like any other, and its revision is the deletion time. Devices
keep tombstone stamps for good, after Recently Deleted purges the content, so an older
envelope can't bring a deleted record back.

**Layout** (integers big-endian; every box is AES-256-GCM written as 12-byte random nonce,
ciphertext, 16-byte tag):

| Bytes | Field |
|---|---|
| 4 | `MGSE` |
| 1 | version, `1` |
| 16 | key ID |
| 32 | random salt |
| 4 | header box length (at most 4096) |
| … | header box |
| … | chunk boxes, in order |

The header and chunk keys are HKDF-SHA256 of the `seal` key with the envelope's salt and
info `madegood.sync.v1.envelope.header` or `…envelope.chunk`, so every envelope has fresh
keys.

- **Header plaintext:** format `1` (u8), record ID (u16 length + UTF-8), revision (i64),
  device (u16 length + UTF-8), body kind (u8: `0` data, `1` tombstone), plaintext length
  (u64), chunk size (u32, 1 MiB in v1), chunk count (u32). A tombstone has length 0.
  **AAD:** `MGSE`, version, `0`, key ID, salt, opaque name (u16 length + ASCII).
- **Chunks:** the plaintext in chunk-size pieces; only the last may be shorter, and an
  empty body is one empty chunk. **AAD:** `MGSE`, version, `1`, key ID, record ID (u16
  length + UTF-8), revision (i64), device (u16 length + UTF-8), chunk index (u32), final
  flag (u8).

A reader rejects a name that is not 64 lowercase hex characters (before using it), an
unknown version, an envelope sealed under another key (by key ID), a
length that differs from what the header implies, any box that fails authentication, and
a record ID whose opaque name is not the one it was delivered under. An authentic but
older envelope is refused by the merge, not the envelope: its stamp loses to the one the
device holds.

**Key check.** Each sync zone holds one record named `key-check`: `MGSK`, version `1`,
the key ID, and HMAC-SHA256 under the `key-check` key of `madegood.sync.v1.key-check`
followed by the key ID. It is created with a conditional save, so when two devices turn
sync on at once exactly one key wins. A device remembers the key it synced a zone with
and never switches to another key, or recreates a removed zone, on the zone's word
alone: the person confirms.

**Pairing invitation.** The QR code holds `madegood-pair:1:<secret>:<service>`, both
base64url without padding: a random 32-byte secret and the inviting device's Bonjour
service instance name. HKDF of the secret (same salt) gives the pairing connection's TLS
pre-shared key (`pairing-psk`, identity `madegood-pair-v1`) and the key that seals the
sync key sent over it (`pairing-transfer`, AAD `madegood.sync.v1.pairing-transfer`).
Nearby connections between paired devices use the `nearby-psk` key with the identity
`madegood-sync-v1`, the same for every key: TLS 1.2 sends the PSK identity in the clear,
so it must not name the key (an earlier draft put the key ID in it; nothing shipped it).

### Session records

What an envelope seals for each session record kind (`apps/apple/App/Sources/Sync/`).
Settings don't sync yet; routes and voyages do ([Route and waypoint
records](#route-and-waypoint-records), [Voyage records](#voyage-records)).

- **`session.recording`** is a **recording container v1**: one deterministic byte string
  of a recording folder's files, so every device that holds a recording holds the same
  body. Integers big-endian:

  | Bytes | Field |
  |---|---|
  | 4 | `MGRC` |
  | 1 | version, `1` |
  | 2 | file count |
  | … | files, sorted by the bytes of their UTF-8 names, each: name length (1), name, size (8), bytes |

  Only `meta.json`, the raw streams (plain or gzipped) and the derived `track.json.gz`
  travel; staging files and transfer markers stay behind. A reader rejects another
  version, any other name (so nothing can be written outside the folder), names out of
  order or repeated, a container without `meta.json`, a `meta.json` whose session ID is
  not the record's, and trailing bytes. A recording made before raw format 2 travels
  converted to version 3, as sharing sends it ([Raw recording v1](#raw-recording-v1)), so
  no device-uptime reading leaves the device; the folder it came from stays as recorded.
  A device on a build from before this conversion (#374) compares raw bytes only, so it
  takes the converted copy for a different recording (an undo from an updated device
  doesn't restore it there): update every device that syncs.
  A recording is immutable: two containers hold the same recording when their raw files
  are byte for byte the same, or are once a version 1 recording on either side is
  converted (the track is derived and each device writes its own from the raw files and
  the person's wind direction). A
  device never overwrites a recording folder it already has with a different one, and a
  copy in Recently Deleted comes back to History when a newer data version arrives (it
  was recovered on another device). A tombstone's revision is the deletion time, which
  starts the 30 days of [Recently Deleted](#recently-deleted-iphone) on every device.
- **`session.trim`** is `{"keptSpans":[{"end":…,"start":…},…],"version":1}` (sorted keys,
  spans on the original recording clock, as in [local trim metadata](#local-trim-metadata)),
  or an empty body for the original recording.
- **`session.details`** is `{"name":…,"notes":…,"version":1,"windFromDegreesTrue":…}`
  (sorted keys, absent fields left out, as in [local session details](#local-session-details)),
  or an empty body for none.

A body of an unknown version is skipped, not applied, and not recorded as applied.

### Route and waypoint records

The [route library](#route-library-iphone) syncs as one record per route and one per
waypoint (`RouteRepository.swift` in `apps/apple/App/Sources/Sync/`), through both
transports like session records. Not for navigation.

- **`waypoint`** is
  `{"arrivalRadius":100,"latitude":10,"longitude":-30,"name":"WP1","version":1}`.
- **`route`** is
  `{"created":1000,"modified":2000,"name":"Harbor run","version":1,"waypointIDs":["…"],"waypoints":[{"arrivalRadius":100,"id":"…","latitude":10,"longitude":-30,"name":"WP1"}]}`:
  the route's order in `waypointIDs` (lowercase UUIDs, a waypoint may repeat) and, once
  each, the waypoints it uses, so a route can be written before their own records arrive.
  `created` and `modified` are Unix seconds.

Keys are sorted. Values are as in the library file: WGS 84 degrees, the arrival radius in
metres. A reader skips (does not apply or record) a body of another version, a position
off the map, a route over 1 000 waypoints, a route whose `waypoints` are not exactly the
ones its order names, or a duplicate; it cleans names and clamps radii as a GPX import
does. A build from before these kinds can't open them: it skips and counts them, so update
every device that syncs.

**One edit, one stamp.** An edit on a device stamps every route and waypoint it changed,
added or removed with one stamp (a removed one as a tombstone): moving a waypoint stamps the
waypoint and its route, and deleting a route stamps its tombstone and its waypoints'. So
when two edits change the same records, the newer one wins all of them.

**Merging.** Each record is last writer wins, as for sessions, with these rules where a
route and its waypoints meet:

- A route replaces the device's copy. A waypoint it uses that isn't on the device is added
  from the route's body. Its own record, when it comes, replaces that copy.
- A waypoint no route uses yet is kept: its route may still be on the way. An edit removes
  only the waypoints it left unused itself.
- A deleted waypoint that a route on the device still uses: if that route's version is
  newer than the deletion, the device keeps the waypoint and stamps it again, as a change
  of its own, so it comes back everywhere (the newer edit of the route included it). If the
  route's version is older, the edit that deleted the waypoint also stamped a newer version
  of the route without it: the waypoint is kept, deleted in the ledger, until that version
  arrives, then removed.
- A route newer than the deletion of a waypoint it uses brings the waypoint back the same
  way: the device adds it from the route's body and stamps it. An edit on the device to a
  route still using such a waypoint stamps the waypoint again too.
- A deleted route goes; its waypoints go with their own tombstones.
- **Collected waypoints (#386).** A route version or deletion that leaves a waypoint the
  route used unused, where the device holds that waypoint live, removes it. The deletion
  is stamped `[revision, "~collected"]`, the revision being the waypoint's own
  (`SyncStamp.collecting`). It orders right after that version (the device ID sorts after
  every device's lowercase-hex ID) and before any later revision. So every device that
  collects the same version writes the same record, whatever order versions reach it in.
  This happens when a device kept a waypoint for a route that has since been changed or
  deleted elsewhere: one device removes the waypoint, another renames the route still
  using it, and the route is then deleted. Collecting follows only from what the device
  holds. A waypoint no route uses yet is still kept for its route on the way. A device
  writes its collected deletions down before it writes its library, so one cut short by a
  crash before its ledger records them is still sent at the next start.
- A collected deletion never outlasts a route that uses the waypoint. A route on the
  device that uses it keeps it, stamped again as a change of the device's own; a route
  that arrives later brings it back the same way, whatever its stamp.

A device that kept such a waypoint and never syncs again leaves its copy unused on the
others (not shown anywhere), as before. A build from before collected deletions
treats one as an ordinary deletion and may keep the waypoint, still deleted in its ledger,
for a route that uses it; update every device that syncs.

### Voyage records

The [voyage library](#voyage-library-iphone) syncs (#123) as one record per voyage, one per
finished leg and one per log entry (`VoyageRecordBodies` in WaterKit,
`VoyageRepository.swift` in `apps/apple/App/Sources/Sync/`), through both transports like
session records, in builds with Voyages (`MADEGOOD_VOYAGES`). JSON keys are sorted; values
are as in the library file.

- **`voyage`** is `{"name":"Passage","version":1}`.
- **`voyage.log`** (one record per entry, `voyage.log/<entry id>`) is
  `{"entry":{…},"version":1,"voyage":{"id":"…","name":"Passage"}}`: the entry as the index
  holds it, and its voyage's lowercase ID and name.
- **`leg.journal`** (`leg.journal/<leg id>`) is a header line,
  `{"leg":{"endedAt":200,"id":"…","startedAt":100},"version":1,"voyage":{"id":"…","name":"Passage"}}`
  (the leg as the index holds it, with its `endingGap` if any), a newline, then the leg's
  saved fixes, oldest first and within the leg (none before its start or after its end),
  one journal line each, as in its `.ndjson` journal. Only a
  finished leg is a record: a leg still recording stays on the device recording it, and is
  sent once it ends.

A reader skips (does not apply or record) a body of another version, a blank voyage name,
a body whose leg or entry ID is not the record's, a leg without an end or ending before it
starts, a time that isn't finite, a fix line it can't read, or fixes out of time order or
outside the leg. A writer leaves such a fix out, so every body it sends can be read.

**Merging.** Each record is last writer wins, as for sessions:

- A voyage is added, or renamed. Its legs and log stay.
- A leg or entry whose voyage the device doesn't have adds the voyage, named as the record
  says, so it can be written before the voyage's own record arrives.
- A finished leg is added with its fixes, in start-time order among the voyage's finished
  legs and always before a leg recording on the device, which stays last. A finished leg
  never changes: one the device has is left as it is.
- A log entry replaces the device's copy, wherever it is, in time order in its voyage. A
  deleted entry goes.
- This version has no way to delete a voyage or a leg: their tombstones are skipped.

**One edit, one stamp.** An edit on the device stamps every record it changed with one
stamp: a voyage made, a leg ended, an entry added, changed or deleted (a tombstone). A
fix, a leg starting or resuming, and auto-leg state are not edits that sync. As for
sessions, an edit first writes down the records it is about to change (an entry it edits,
adds or deletes, the leg it ends) with a digest of each body before it, so one cut short
before its record is recorded at the next start, or before the next voyage edit, whichever
comes first. The scan stamps whatever the ledger doesn't know (a library from before sync
was set up): log entries, finished legs, and voyages, except a voyage added on this device
for a leg or entry from another device, whose own record is on its way (kept in the sync
state as `voyagesFromSync` until it arrives).

A build from before these records, or one without Voyages (Release today), skips and
counts them without recording them as applied, so a build with Voyages still applies them
later.

### CloudKit layout

iCloud sync stores records in the private database of the person's own iCloud account,
in the container `iCloud.<bundle ID prefix>`, in one custom zone, `MadeGoodSync`:

| Record type | Record name | Fields |
|---|---|---|
| `SealedRecord` | the record's opaque name (64 hex characters) | `envelope` (bytes) when the envelope is at most 512 KiB, otherwise `envelopeAsset` (asset): exactly one of them |
| `KeyCheck` | `key-check` | `check` (bytes): the serialized key check |

There are no other fields: no dates, sizes, kinds, session IDs or device names. Apple sees
CloudKit's own metadata (record sizes and change times). The key check is created with a
save that succeeds only if the zone has none (`.ifServerRecordUnchanged` on a new record),
so exactly one device's key wins a race. A device's sync state (its ledger, the pinned
key ID, CKSyncEngine's state and each record's last server change tag) stays in its
Application Support folder, outside backups ([device-sync.md](device-sync.md)).

### Nearby sync v1

Nearby sync ([device-sync.md](device-sync.md#nearby-devices)) runs over TCP and TLS
between devices on the same network, found with Bonjour: `_madegood-sync._tcp` for sync,
under a random instance name (`mg-` and 16 base-36 characters) with no TXT record, and
`_madegood-pair._tcp` for pairing, under the invitation's service name.

**TLS.** Version 1.2 only, cipher suite `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256`
(`0xCCAC`), no certificates. The pre-shared key is the sync key's `nearby-psk` key with
identity `madegood-sync-v1`, or, when pairing, the invitation's `pairing-psk` key with
identity `madegood-pair-v1`. Each side checks the negotiated version and suite after the
handshake and closes anything else. (Network.framework can't use an external PSK with TLS
1.3.)

**Frames.** Each frame is a u32 big-endian length of what follows, a type byte and the
payload. Integers are big-endian; a name is an opaque name, 64 lowercase hex characters.

| Type | Frame | Payload |
|---|---|---|
| 1 | hello | `MGNS`, version `1` (u8) |
| 2 | inventory | final (u8, 0 or 1), count (u32), then each: name (64), revision (u64), device length (u8, 1–255), device (UTF-8) |
| 3 | request | final (u8), count (u32), names (64 each) |
| 4 | record | name (64), then the sealed envelope ([Sync envelope v1](#sync-envelope-v1)) to the end of the frame |
| 5 | absent | name (64): a requested record the sender has nothing newer of now |
| 6 | served | empty: every record of the oldest unanswered request was sent |
| 16 | pairing request | `MGNP`, version `1` (u8) |
| 17 | pairing key | the sync key sealed with the invitation's `pairing-transfer` key |

**Exchange.** Both sides send hello, then their inventory: the newest stamp of every
record they hold, tombstones included, in frames of at most 4096 items, the last marked
final. Each side then requests the names where the other's stamp is newer than its own (or
it has none), and the other answers each request with record frames (recordings first),
`absent` for any it has nothing of now or whose envelope is over the frame limit (it then
leaves that version out of its inventories), then `served`. A device restoring a session
also requests the session's trim and details by name in each round, whether listed or not,
and ends the restore once both were answered by requests made since it began. Received envelopes are opened and
merged exactly as from iCloud. After that, either side may send more inventory frames
listing versions that changed since; a version is listed once per connection.

**Pairing.** The joining device sends a pairing request; the inviting device answers with
one pairing key frame and closes. It answers only the first connection that completes the
handshake, within the invitation's 120 s.

**Limits.** A frame other than a record is at most 1 MiB; a record frame's envelope at
most 256 MiB (larger records don't sync nearby); an inventory or request lists at most
4096 items per frame and 250,000 in all, and the inventories of one connection together
name at most 250,000 records; a pairing key frame is at most 256 bytes. An
unknown type, a frame over its limit, a bad length or name, another version, a second
hello, or a record nobody asked for closes the connection. So does 60 s with no byte
either way while the device has no work for the connection.

---

## Privacy

Both formats contain precise locations and times. Before a recording goes into
`fixtures/` or an issue, run `scripts/anonymize-track` on it. It moves positions to
a fake origin, keeping distances and bearings; shifts every timestamp to a fixed
date; and replaces the session ID. See `fixtures/README.md`.

The iPhone's maps load map images from Apple Maps, so Apple sees the area being viewed,
as with any tile map.
