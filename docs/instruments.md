# Boat instruments

Phase 6 connects the iPhone to a boat's instruments over the local network: a Wi-Fi
gateway speaking **NMEA 0183** over TCP or UDP (most convert NMEA 2000), or a **Signal K**
server (JSON over a WebSocket). See [PLAN.md §5b](PLAN.md#boat-instruments-nmea) and the
roadmap's Phase 6.

This document covers the parser in WaterKit (#129), which is pure Swift and tested on
Linux, and the iPhone's connection to the instruments (#128). True wind, the depth log,
engine hours and polars follow in #130.

## On the iPhone

Voyages > Instruments sets where the instruments are and shows what arrives, so a sailor
can check the connection before relying on it. It is part of Voyages (`MADEGOOD_VOYAGES`),
so TestFlight builds have it too (docs/releasing.md, "Voyages"); it stays off until set up. The code is in
`apps/apple/App/Sources/Instruments/`.

| Type | Connects to | Default port |
|---|---|---|
| NMEA 0183 (TCP) | the gateway's TCP server, at the address entered | 10110 (IANA's NMEA port; some gateways use 2000) |
| NMEA 0183 (UDP) | nothing: listens on this iPhone for datagrams sent to it | 10110 |
| Signal K | `ws://<address>:<port>/signalk/v1/stream?subscribe=self` | 3000 |

- **Links** use Network framework on the local network only: Wi-Fi, or a wired adapter on
  the boat's network, never cellular or peer-to-peer Wi-Fi. TCP and the WebSocket time
  out after 10 s and use keepalives. UDP keeps up to 16 senders' flows; past that the
  oldest goes, as UDP never says a sender (a restarted gateway) went away.
- **UDP broadcast** isn't received yet: iOS delivers broadcast and multicast only to apps
  with Apple's multicast networking entitlement, which has to be requested. A gateway set
  to send to this iPhone's address works.
- **Signal K** servers that require a login aren't supported yet; read-only access, the
  usual default, works. MadeGood reads only this boat's deltas.
- **Readings** keep the latest of each kind (depth per reference, engine speed per
  engine). A reading older than 10 s shows as old, with its age.
- **Reconnecting:** after a failure the feed waits 1, 2, 4… up to 30 s before trying
  again. Returning to the app tries again at once, and data arriving resets the wait.
- **Local Network permission:** the first connection asks for it. If it is off, the
  status says where to turn it on. The purpose string mentions instruments and
  nearby sync (docs/app-store.md).
- **On the voyage:** while following a route, the route dashboard shows Instruments
  tiles under its own: apparent wind, true wind (angle and speed, or else direction and
  speed over ground), depth (under the keel, else under the transducer), boat speed
  through the water, heading (true, else magnetic) and water temperature. An active
  voyage's page lists the same readings. Only readings under 10 s old show; with none
  the tiles are gone and the voyage page says so. Speeds use the sailing display units.
- **Settings** stay on this iPhone (`instruments.source`, `instruments.enabled`); they
  aren't synced settings.
- **Demo:** `-demoInstruments` replaces the connection with synthetic NMEA at the fake
  origin, for UI tests and screenshots (`PhoneInstrumentsUITests`); add
  `-demoInstrumentsOn` to start with the connection already on.

## Readings

Both protocols decode to the same `InstrumentReading`s
(`packages/WaterKit/Sources/WaterKit/Instruments/`). Each comes as an `InstrumentSample`
with its source (an NMEA talker ID such as `II` or `GP`, or a Signal K source such as
`can0.115`) and the source's own time for it, when it gave one.

Units are SI, as everywhere in WaterKit:

| Reading | Unit | Notes |
|---|---|---|
| Apparent wind angle, true wind angle | degrees, (−180, 180] | off the bow, positive to starboard; true wind is referenced to the water |
| Apparent wind speed, true wind speed | m/s | |
| Wind direction, wind speed over ground | degrees true, m/s | where the wind blows from |
| Depth | m | below the transducer, the surface or the keel; below the keel can be negative |
| Speed through the water, speed over ground | m/s | |
| Heading, course over ground | degrees, [0, 360) | true or magnetic, as the source says |
| Magnetic variation | degrees | east positive |
| Position | degrees (WGS 84) | |
| Time | seconds since 1970, UTC | from RMC, ZDA or Signal K `navigation.datetime` |
| Water and air temperature | °C | as `WaterWeather`; Signal K's kelvin are converted |
| Air pressure | Pa | |
| Engine speed | revolutions per second | by engine ID; shown as rpm |

The parser derives nothing. A magnetic heading is not turned into a true one, and apparent
wind is not turned into true wind. That is #130's work, where it can choose between
sources.

## NMEA 0183

A line is checked before it is read:

- It starts with `$`, or `!` for AIS, which is framed but never read.
- It holds printable ASCII only.
- After any tag block, it is at most 256 characters. NMEA allows 82, but some gateways
  write longer XDR sentences.
- A checksum, if present, matches. A sentence without one is accepted: NMEA 0183 makes it
  optional for most sentences.

An NMEA 4.10 tag block (`\c:946728000,s:gw0*2A\`) needs a valid checksum. Its `c:` time
is read in seconds, or as milliseconds when the value is too large for seconds, as some
loggers write it.

`NMEALineReader` splits a byte stream into lines at CR, LF or both. TCP delivers sentences
in arbitrary chunks, and one UDP datagram can hold several. A line over 1024 bytes is
dropped up to its end.

A sentence reads as nothing when its instrument marks it invalid: status `V`, GPS fix
quality 0, or mode `N`. Any other sentence type, and any proprietary `$P…` sentence, also
reads as nothing. An empty or non-numeric field is left out, and the rest of the sentence
still counts.

| Sentence | Reads |
|---|---|
| MWV | apparent (`R`) or true (`T`) wind angle and speed; speed in knots, m/s, km/h or statute mph |
| VWR, VWT | apparent and true wind, 0–180° to port (`L`) or starboard (`R`) |
| MWD | true wind direction (the magnetic one needs variation: skipped) and speed |
| MDA | air pressure (bar, else inches of mercury), air and water temperature, true wind direction and speed |
| DPT | depth below the transducer; with an offset, also below the surface (positive) or the keel (negative) |
| DBT, DBS, DBK | depth below the transducer, surface or keel, from metres, else feet, else fathoms |
| VHW | true and magnetic heading, speed through the water |
| HDG | magnetic heading (sensor heading plus deviation), magnetic variation |
| HDM, HDT, THS | magnetic or true heading |
| RMC | position, speed and course over ground, date and time, magnetic variation |
| GLL, GGA | position (GGA's altitude is not read) |
| VTG | true and magnetic course over ground, speed over ground |
| ZDA | date and time |
| MTW | water temperature (°C) |
| RPM | engine speed (`E` only; a shaft, `S`, is skipped) |
| XDR | temperature (`C`), barometric pressure (`P`, in bar or Pa) and tachometer (`T`, rpm), by transducer name: below |

RMC's two-digit years run from 1980 to 2079.

XDR transducer names differ by gateway, so they are matched by substrings, ignoring case:

- **Water temperature:** `WATER`, `ENV_WATER_T`, `SEA`.
- **Air temperature:** `AIR`, `ENV_OUTAIR_T`, `OUTSIDE`.
- **Pressure:** only a barometer counts: `BARO`, `ENV_ATMOS_P`, `ATMOS`.
- **Engine:** a tachometer named with `ENG` or `RPM`. The digits at the end of the name
  are the engine ID (`ENGINE#0` is engine `0`); a name without digits is engine `0`.

Other names, such as oil pressure or coolant, are not read.

## Signal K

`SignalKDecoder` reads a server's WebSocket stream, one JSON message at a time.

The hello names the boat (`self`). Deltas are read only for this boat: those with no
context, with `vessels.self`, or with the hello's `self`. Every other vessel, such as an
AIS target, is skipped, and so is everything before the hello that names a context.

A value that is null (the server doesn't know it), or of the wrong JSON type, is skipped.

The paths read:

| Path | Reading |
|---|---|
| `environment.wind.angleApparent`, `speedApparent` | apparent wind |
| `environment.wind.angleTrueWater`, `speedTrue` | true wind (water) |
| `environment.wind.directionTrue`, `speedOverGround` | wind direction and speed over ground |
| `environment.depth.belowTransducer`, `belowSurface`, `belowKeel` | depth |
| `navigation.speedThroughWater`, `speedOverGround` | speeds |
| `navigation.headingTrue`, `headingMagnetic`, `magneticVariation` | heading, variation |
| `navigation.courseOverGroundTrue`, `courseOverGroundMagnetic` | course |
| `navigation.position`, `navigation.datetime` | position, time |
| `environment.water.temperature`, `environment.outside.temperature` | °C, from kelvin |
| `environment.outside.pressure` | air pressure |
| `propulsion.<id>.revolutions` | engine speed, engine `<id>` |

## Test logs

The tests in `InstrumentParsingTests` decode three logs in
`packages/WaterKit/Tests/WaterKitTests/Resources/`:

- `nmea-instrument-bus.nmea`: an instrument bus through a multiplexer, with CR LF line
  ends.
- `nmea-gateway.nmea`: a Wi-Fi gateway log with tag blocks, plus AIS, proprietary,
  invalid and unsupported sentences.
- `stream.signalk.ndjson`: a Signal K server's hello and deltas, including another vessel.

All three are **synthetic**. They are written in the style of each kind of source, at the
fixtures' fake origin (10°N 30°W) on 2000-01-01, and each test feeds them in several chunk
sizes.

Logs recorded on real boats are still to come, as the exit criterion asks for two gateway
brands or a Signal K server. They are published anonymized, as below.

## Anonymizing a log

Positions, times, magnetic variation, AIS, the server's name and source names all reveal
where, when and whose a boat is. `scripts/anonymize-track` takes an instrument log as it
takes a recording, and keeps the format, which the file name gives: `*.nmea` for NMEA
0183, `*.signalk.ndjson` for a Signal K stream (one JSON message per line).

```sh
scripts/anonymize-track capture.nmea "$stage/log.nmea"
scripts/anonymize-track capture.signalk.ndjson "$stage/log.signalk.ndjson"
scripts/anonymize-track --check "$stage"
```

`InstrumentLogAnonymizer` in WaterKit does the work:

- **Only what the parser reads stays.** In NMEA, the `$` sentences of the types above,
  each written back with a checksum; AIS (`!`), proprietary (`$P…`), text, waypoint,
  route and satellite sentences go. A sentence keeps only its standard fields, and each
  must be a plain number or one letter where the standard has one: extra fields and text
  are cleared. In Signal K, only this boat's deltas, with only the paths above; the
  hello keeps no server name, and other vessels go.
- **Positions** move to the fake origin (10°N 30°W) as a track's do, keeping distances
  and bearings from the first position. GGA's altitude, geoid separation and DGPS
  station are cleared.
- **Times** shift by whole seconds so the first absolute time (a tag block's `c:`, RMC,
  ZDA or a Signal K timestamp) is 2000-01-01 12:00:00 UTC. A log with only times of day
  starts at noon. ZDA's zone becomes 00, Signal K times are written in UTC, and a date
  without a valid time goes.
- **Magnetic values** are written as if the variation were 0, so magnetic equals true:
  HDG, HDM, the magnetic parts of VHW, VTG, MWD and MDA, RMC's variation, and Signal K's
  magnetic heading, course and variation. The variation comes from the log (HDG, RMC or
  Signal K) or, without one, from the World Magnetic Model at the first position and
  time. Where neither gives it, magnetic values are dropped.
- **Names:** tag blocks keep only `c:`; XDR transducers become `ENV_WATER_T`,
  `ENV_OUTAIR_T`, `ENV_ATMOS_P` and `ENGINE#0`…; engines are numbered 0, 1… in order of
  appearance, in RPM, XDR and Signal K alike; Signal K sources become `source0`…, and
  each value keeps only its reading. Numbering stops at 99: values from a hundred-first
  engine or source go. A server version keeps up to three short numbers, else it
  becomes 2.0.0.

The command checks its output, and `--check` (which CI runs over `fixtures/`) checks a
log on its own with `InstrumentLogCheck`: every line must be one the anonymizer could
have written. Review the log by eye too, then publish it as fixtures/README.md
describes.
