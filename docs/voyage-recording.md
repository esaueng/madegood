# Voyage recording: adaptive sampling, moored mode, departure and arrival

Voyages are compiled into builds with `MADEGOOD_VOYAGES`: Debug, and Release (TestFlight)
since 1.1 (docs/releasing.md, "Voyages"). Sessions recording is unaffected by everything here.

The decisions live in WaterKit, which is pure Swift and tested on Linux:

- `VoyageSamplingPolicy` decides which fixes a leg keeps and holds the low-power
  location settings.
- `VoyageDepartureDetector` is the departure and arrival state machine. It also says
  which `VoyageLocationDemand` (navigation or low power) the phone should ask for.

- `VoyageAutoLegs` (#216) runs the detector for a voyage between and during its legs,
  says when to start or end one, and holds what survives a relaunch.

The iPhone recorder (`VoyageRecorder`) uses the policy for the fixes a leg keeps, maps
each demand to Core Location, and starts and ends legs on the detector's events (see
"Legs that start and end by themselves"). Every value is SI (m, s, m/s, degrees true).
Speeds are Doppler speeds (`CLLocation.speed`), never speeds derived from position
differences.

## Sampling rates

| Phase | Location demand | Incoming fixes | Fixes kept in the leg |
|---|---|---|---|
| Under way, steady course | navigation | about 1 Hz, for the display | one every 8 s, or sooner once the boat is clearly 100 m from the last kept fix at 0.8 m/s or more |
| Under way, turning (≥ 20° since the last kept fix) or just after a stop | navigation | about 1 Hz | one every 5 s |
| Stopped during a leg (below 0.4 m/s, moving again at 0.8 m/s) | navigation | about 1 Hz, or none while Core Location pauses for a stationary phone | one every 60 s |
| Departing (checking a possible departure) | navigation | about 1 Hz, for at most 5 min per wake | the fixes since the wake start the new leg |
| Moored or anchored between legs | low power: 100 m accuracy, 25 m distance filter | none while the boat lies still, a few an hour as it swings | none |

A steady passage keeps about 450 fixes an hour, at most 720 an hour while turning. A boat
at 12.5 m/s (about 24 kn) or faster keeps a fix every 100 m. Silence in the incoming
stream longer than 30 s during a leg is recorded as a capture gap, unless Core Location
reported that it paused because the phone is stationary.

## Departure and arrival

`VoyageDepartureDetector` uses hysteresis on speed, distance from the mooring, and time.

| Parameter | Value | Meaning |
|---|---|---|
| `underwayAbove` | 1.0 m/s (about 1.9 kn) | making way |
| `stoppedBelow` | 0.5 m/s (about 1 kn) | stopped. Speeds in between neither start nor cancel anything |
| `wakeRadius` | 75 m | a moored fix this far from the mooring switches to full GPS |
| `departureRadius` | 150 m | distance from the mooring a departure needs |
| `departureHold` | 60 s | time at or above `underwayAbove` a departure needs |
| `departureTimeout` | 300 s | full GPS goes back to low power if no departure is confirmed in this time |
| `arrivalRadius` | 100 m | the boat must stay within this distance of where it stopped… |
| `arrivalHold` | 600 s | …for this long to count as arrived |

Distances are "clear" distances: the distance minus the fix's horizontal accuracy, so a
coarse fix cannot trigger a departure or cancel an arrival on its own. Silence longer
than 30 s between fixes (`maxSilence`) restarts the departure and arrival holds, because
the boat may have moved unseen. When Core Location reported the phone stationary through
the silence (the caller passes `stationaryBefore`), the pause can complete an arrival,
but it still restarts the departure run.

- **Moored.** The mooring is the running mean of the boat's fixes, weighted by accuracy.
  A fix at or above 1.0 m/s, or clearly more than 75 m from the mooring, wakes the
  detector into Departing.
- **Departing.** A departure is confirmed when the speed has stayed at or above 1.0 m/s
  for 60 s (a fix below 0.5 m/s restarts that run) and the boat is clearly 150 m from
  the mooring. It is dated back to the waking fix, and the detector hands over every
  fix since then so the new leg starts where the boat started moving. Without a
  confirmation within 300 s of the wake, the detector goes back to Moored. If the boat
  is making way (1.0 m/s or more), or is clearly more than 75 m from the mooring and
  still moving (0.5 m/s or more), it wakes again from the current fix, measured from
  the same mooring. If the boat has
  stopped, or the fix has no Doppler speed, and it is now clearly more than 75 m from
  the old mooring, as after a dragged anchor or a move to another berth, the mooring
  restarts at its new position.
- **Under way.** A fix below 0.5 m/s starts a stop where it was taken. A fix at or
  above 1.0 m/s, or one clearly more than 100 m from where the stop started, cancels it.
  A stop that lasts 600 s is an arrival, dated back to the stop's first fix. The mean
  position during the stop becomes the mooring.

A leg started by hand at the dock starts the detector in Moored, so loading the boat
before casting off is not an arrival. Arrivals are only detected after a departure.

## Legs that start and end by themselves

A voyage's legs start and end by themselves (#216) from the moment a leg is started by
hand, or Watch for Departure is tapped on a voyage without an active leg. End Leg (by
hand) and Stop Watching turn it off. One voyage at a time does this.

- **Feeding.** The recorder feeds the detector every usable fix, including the ones a
  leg's sampling skips. A fix after Core Location reported the phone stationary is
  passed as `stationaryBefore`.
- **Arrival.** The active leg ends at the arrival, dated back to the stop's first fix
  (`VoyageStore.endLeg(arrivedAt:)`): the index is saved first, then the fixes the leg
  saved after it, all at the stop, are removed from its journal. Reading a leg ignores
  fixes after its end, so a crash between the two loses nothing. Following a route ends
  with the leg. The phone then watches for the next departure from the stop's mean
  position.
- **Departure.** While watching, a confirmed departure starts a leg in the same voyage at
  the fix that woke the detector, then records the fixes since then through the leg's
  sampling.
- **Failures.** A leg start or end that can't be saved stays pending
  (`VoyageAutoLegs.pending`), and each fix tries it again while the detector goes on
  seeing the fixes. A pending start gains the usable fixes since, and is dropped if the
  boat stops again first; a pending end is dropped if the boat departs again first, and
  the leg goes on. Starting or ending a leg by hand drops it too. The state is saved only
  once the action is done. Ending a leg by hand removes `auto-legs.json` before it saves the leg's
  end, so a crash between the two leaves the leg recording, never the voyage watched
  again; if the end fails and the file can't be put back, the leg records on without
  ending by itself, as it would after a relaunch.
- **Location.** Full GPS (`CLLocationUpdate.liveUpdates(.otherNavigation)`) while a leg
  records or a departure is checked. While moored between legs, low power: a
  `CLLocationManager` with `desiredAccuracy` 100 m, `distanceFilter` 25 m, background
  updates allowed and automatic pauses off. The background activity session stays open
  in both, so the blue location indicator shows while watching.
- **Relaunch.** The voyage, whether the boat has departed, and the mooring are saved in
  `auto-legs.json` (formats.md, "Voyage library"): on each departure and arrival, when
  the mooring has moved 10 m from the saved one, and when the feature is turned on or
  off. A relaunch resumes under way, or moored at the saved mooring. A departure that was
  being checked starts over from the mooring.
- **Screen.** The voyage shows Moored, Leaving the mooring, Under way or Stopped; while
  watching, Start Leg, Stop Watching, and Resume Watching after location stopped.

### Known limits

- Ending the active leg at the arrival removes the fixes of the 10-minute stop. The
  mooring keeps their mean.
- The phone isn't relaunched by low-power location: if iOS ends the app while it watches
  at the mooring, watching resumes the next time the app opens.
- The UI test drives a scripted passage (`-demoVoyageAuto`) on its own clock; Core
  Location's behavior in each mode is checked only on a device.

### Known limits

- A departure slower than 1.0 m/s, such as creeping out of a marina, is detected only
  once the boat speeds up. The fixes before the wake are not part of the leg. Start the
  leg by hand for a slow exit.
- A boat drifting slower than about 0.17 m/s (0.3 kn) for 10 minutes stays within
  100 m and looks like an arrival.
- Low-power fixes without a Doppler speed wake the detector only by distance, so a
  departure seen only through coarse fixes is noticed later than one with GPS speed.

## On the watch

While the iPhone records a leg, or waits for the next one to start by itself, the watch
shows the voyage (#126): a card on its start screen above the sports, and a page with the
voyage's name, whether a leg is recording or the boat is moored waiting to leave (with
the auto-leg status), the leg's time and distance so far, the last fix's speed and course
over ground (Doppler speed; dimmed once the fix is over a minute old), the latest log
entry, and why recording stopped, if it did.

The iPhone sends it over WatchConnectivity (`VoyageGlance`, `WatchVoyageLink`) only while
the watch app is reachable: at once when the voyage, phase, status, leg, latest entry,
a problem or the leg's distance changes, and otherwise at most every 5 s. Nothing is
queued. The watch asks for it when its app becomes active and every minute while it shows
one, and hides it after 5 minutes without word from the phone. The messages are ordered
like the route glance's (docs/metrics.md, "Following a route"). The leg's distance is read
from its fixes off the main thread, only while the watch is in reach (or asks), and at
most once a minute, whether the last read worked or not. A UI test drives the page with
glances the demo sends (`-demoVoyageGlance`).

**Log Entry** on the page lists the one-tap events (docs/voyage-log.md): Engine On, or
Engine Off while the log says it runs, Reef, Shake Out, Sail Change, Waypoint and Watch
Change. A tap logs the event at the time of the tap, in the voyage the page shows
(`VoyageQuickEntry`):

- While the iPhone is in reach, the watch sends it as a message, and the iPhone's reply
  says whether it was saved ("Logged: Reefed") or why not.
- Otherwise, or when the message fails, the watch queues it (`transferUserInfo`) and says
  so. WatchConnectivity delivers it when the iPhone is back in reach, even if the watch
  app has closed.
- Both ways carry the watch's entry ID, which becomes the log entry's ID. The iPhone
  remembers the IDs it saved (the last 1000), so an entry that arrives both ways is
  logged once, and stays deleted if it was deleted in between.
- A queued entry the iPhone can't save when it arrives (the library unreadable, say) is
  kept on the iPhone, across launches, and tried again when the library opens, before the
  next entry from the watch, and every minute while it waits (also while the library
  can't be opened): the watch no longer holds it.

The iPhone saves it like a tap on its own screen (`VoyageQuickLog.entry`): the position,
course and speed from the leg's fixes at or before the tap, the barometer, and the reefs
counted from the log. A Reef or Shake Out that arrives after one-tap reef entries made
later counts their reefs again (`VoyageQuickLog.reefCounts`), unless a later count was
given by hand; the entry and the new counts are worked out from the library as it stands
in the edit (a count sync just changed counts) and saved in one write, in place. It refuses an entry for a voyage it doesn't have, or one tapped
more than 5 minutes ahead of its own clock. A UI test logs entries with `-demoVoyageLog`,
which saves them as the iPhone would.

**MOB** comes first on the page. A tap marks man overboard on the watch as its session
controls do (docs/metrics.md, "Man overboard"), and the watch shows the way back. With no
session on the watch, the workout mirror can't carry the mark to the iPhone, so the watch
sends its marks, and the ones it cleared, whenever they change (`WatchManOverboardMarks`,
`WatchManOverboardLink`):

- as a message while the iPhone is in reach;
- queued (`transferUserInfo`) otherwise, or when the message fails;
- once more when the watch's connection becomes active, so a change made before that
  goes out.

The iPhone follows them as it follows a mirrored session's marks
(`ManOverboard.applyMirrored`, `WatchManOverboardReceiver`): a new mark becomes its own,
with the man-overboard haptic, and stays until cleared on the iPhone or the watch. The
watch keeps one link ID and numbers its snapshots, and the iPhone drops one older than a
snapshot it already accepted, so a queued snapshot arriving late never brings back a
cleared mark. An accepted snapshot is saved until it is applied: if iOS ends the app in
between, the next launch completes it.

Every man-overboard mark made or taken on the iPhone while a leg records, or the voyage
waits for its next leg, goes in that voyage's log (`VoyageManOverboardLog`): "Man
overboard", "(Apple Watch)" for one from the watch, and "approximate position" for an
approximate pin, at the time of the press and the pinned position, under the mark's ID.
A mark pressed before the voyage's first leg isn't logged. When the pin moves toward the
press, the entry's position moves with it. A logged entry the user deleted stays deleted.
A mark that reaches the iPhone after the voyage stopped recording and watching isn't
logged.

## Battery

PLAN.md §8 sets the Phase 5 exit criterion: an overnight passage recorded at 25 % or
less of the phone's battery per 24 hours, screen off. That is unverified. It needs a
physical iPhone on a real passage, and the simulator cannot measure power. The design
leans on three things. The phone writes few fixes, and the journal is append-only. It
uses low-power location between legs, so the GPS can sleep at anchor. It spends at most
5 minutes of full GPS per false alarm. Full GPS at 1 Hz while under way is the main cost
and has not been measured.

## Formats

The sampling changes do not alter any stored format. Legs that start and end by
themselves add `auto-legs.json` beside the index; the detector's other state lives in
memory. The voyage index, leg journals and `auto-legs.json` are described in
[formats.md](formats.md#voyage-library-iphone); log entries (#292) added
version 2 of the index ([voyage-log.md](voyage-log.md)).
