# Metric definitions

How MadeGood computes each metric. The code is the reference implementation
(`packages/WaterKit`); this page says what it does and why, and changes with it. All
values are SI internally (m, s, m/s, degrees true) and converted only for display.

Live metrics come from `SessionEngine`, which runs on the watch or phone during a
session and only uses data it has already seen. Samples with a non-finite time are
ignored. Session detail on the iPhone replays the recording through the same engine
(`SessionReplay`), so live and after-session values match, and adds analyses that need
the whole track: sailing maneuvers and wind, paddling distance splits, and stroke
analysis from the raw recording.

## Where each metric is shown

| Metric | Watch and iPhone, live | iPhone session detail | Stored in track v1 `summary` |
|---|---|---|---|
| Distance, moving time, elapsed time, average speed | yes | yes | yes |
| Max speed 2 s and 10 s | yes | yes | yes |
| Heart rate (current, average, max) | yes | yes | average and max |
| Heart-rate zones (all sports) | watch: current zone | iPhone: time in each zone | — |
| Laps | yes | yes | yes |
| Windsurf speed categories | yes | yes | yes |
| Strokes, stroke rate, distance per stroke, sides | yes | yes, from the raw recording | no |
| Paddling 1 km splits | no | yes (replay) | no |
| Paddling fastest 500 m, 1 km, 5 km | no (on the watch they feed the new record alert) | yes (replay) | no |
| Personal records | watch: new record alert only | iPhone: History → Personal records | no |
| Paddling 100-stroke intervals | no | yes (replay, from the raw recording) | no |
| Sailing wind axis, VMG, tacks and gybes | yes | yes | yes |
| Motorboat trip, engine time, fuel estimate | yes (watch: Trip log page and finish summary) | yes | no (the summary has the distance) |
| Motorboat log total | iPhone only (it needs the iPhone's library) | yes | no |
| Back to launch | yes (watch: Back to launch page; iPhone: card) | no | no |
| Windward mark, laylines, VMG to the mark | sailing: watch Mark page; iPhone card while mirroring | no (the mark is recorded, not yet drawn) | no |

Units are converted for display only. In the apps they are set per sport and default
("Automatic") to knots and nautical miles for sailing, windsurfing and motorboating, and
km/h and km for kayak, canoe and SUP.

## GPS cleaning

`GPSFilter` decides fix by fix whether to use a location. A fix is rejected when:

| Rule | Default |
|---|---|
| Its time is before the session start (a cached fix delivered as recording begins) | — |
| Live, its time is before a manual pause or resume and a fix from after that event has already come (fixes out of their own order): it counts for nothing, though the filter still tracks its position if it is newer than the last one it used. Replay sees samples in time order | — |
| Its time is not finite, or not after the last accepted fix | — |
| Latitude or longitude is missing or out of range | — |
| Horizontal accuracy is missing or worse than the limit | 25 m |
| Doppler speed is above the limit | 50 m/s (about 97 kn) |
| Trusted Doppler speed (below) changed faster than the limit since the last accepted fix | 8 m/s² |
| The position moved further than the Doppler speed allows | see below |

**Fixes and taps.** A pause, resume or lap takes effect at the tap, while a fix reaches the
engine up to a second or so after it was measured. What a fix counts for goes by its own
time, not by when it came: one measured before the tap, or at the same moment, counts as
before it. Live, a fix that comes after such a tap is put back in its place: the engine goes
back to before the tap and reads the fix and the taps since again, in time order. So a pause
is shown at once and the totals can still gain the last step before it when its fix comes,
and live totals, laps and run callouts agree with replay, which reads every sample in time
order. Fixes come in their own order, so this ends with the first fix from after the last
tap, or without GPS 5 min after the first tap.

**Jumps.** The step from the last accepted fix may be at most
`1.5 × max(speed now, speed before) × Δt + both accuracy radii + 20 m`. When neither
fix has a Doppler speed, the speed limit stands in for it.

**Recovery.** After 5 rejections in a row, or 30 s after the last accepted fix, the
next usable fix is accepted as a new anchor. The step to an anchor counts toward
neither distance nor moving time, so a relocation (or a bad first fix) cannot add a
phantom leg.

**Trusted Doppler.** An accepted fix's Doppler speed is used for metrics only when it is
finite, not negative and its reported speed accuracy is no worse than 2 m/s (about
3.9 kn). A reading without a speed accuracy is used, as older recordings have none.
Otherwise the live engine treats the speed as unknown (auto-pause, under-way time, gap
bridging, current and max speeds, speedsurfing categories, live sailing), and the
acceleration rule above skips it, so an untrusted reading cannot get a reliable fix
rejected. The fix's position still counts, and its reading still bounds its step's
distance (see "Distance"), as the best evidence there is. A single bad reading cannot set a best this way: in one review case a
15 m/s reading at 10 m/s accuracy in a steady 8 m/s run made the 2 s best 11.5 m/s.

**GPS gaps.** An interval between accepted fixes longer than 5 s, or one that ends at a
re-anchor, is a GPS gap: nobody observed what the boat did in it. Auto-pause holds and
max-speed windows never span one. Distance and moving time count one only when the
Doppler evidence on both sides supports it (see "Distance").

**Course over ground** is the receiver's Doppler course, smoothed with a circular
exponential filter (time constant 3 s) so it does not jump across north. It is only
updated at 0.5 m/s or faster, because course is meaningless when stopped.

## Distance

The sum of great-circle steps between consecutive accepted fixes while the session
is not paused (spherical Earth, about 0.5 % from WGS 84), each limited by Doppler:

- **A step counts at most what the Doppler speed allows:** the faster of the two fixes'
  Doppler readings (or the one known), trusted or not, times the time between them. Position jitter while
  stopped therefore adds nothing: an hour at a berth with positions alternating ±3 m and
  Doppler 0 used to log 21.6 km (11.7 nm) at a 6 m/s average, and now logs 0. Slow drift
  counts at most its Doppler distance (0.2 m/s allows 0.2 m a second). The faster reading
  rather than the mean bounds the step, so a real change of speed between two fixes is
  not cut short. A step with no Doppler reading at either end has nothing to bound it and
  counts in full.
- **A GPS gap counts only when the boat was under way at both ends and moved all the
  way:** both trusted speeds at least 1.0 m/s (the under-way speed), and the straight
  line between the fixes no longer than the GPS filter's jump limit allows for them and
  at least half of what the slower speed covers in the gap. Two moving ends only 4 m
  apart after 6 minutes mean the boat stopped or turned back, so that gap is unknown. The gap's time then counts as moving time, and
  its distance is the straight line between the fixes, limited as above: the least the
  boat covered. A 6-minute outage in a 10 m/s run keeps its 3.6 km and 6 minutes instead
  of losing them. A gap with a slow, stopped or unknown end, or a jump the speeds cannot
  explain, or a line too short for continuous movement, is unknown: neither its time nor
its distance counts. A boat that stops for part of a gap but still covers half the
slower speed's distance in it is credited the whole gap; the 50 % share is a heuristic,
not yet calibrated on recordings.

Paddling splits and planing time use only observed intervals (5 s or shorter), so they
leave bridged gaps out. Lap totals include a bridged gap, split at a lap mark inside it
in proportion to time, like any other credited interval.

## Speed

Speeds always come from the receiver's Doppler measurement, never from position
changes, which on a wrist are dominated by noise.

- **Current speed:** the mean Doppler speed of the accepted fixes in the last 3 s.
  It is blank when the newest fix with a speed is more than 5 s old.
- **Average speed:** distance divided by moving time. Distance never exceeds what the
  Doppler speeds allow (see "Distance"), so position jitter cannot raise it. `waterkit-replay` prints distance,
  moving time and this average on its `Moving` line, as session detail shows them; its
  `Distance` and `Avg speed` lines are diagnostics over every accurate fix, pauses and
  vehicle legs included.
- **Max speed (2 s, 10 s):** the best time-weighted mean of trusted Doppler speed over a
  window of exactly that length, treating speed as linear between readings. A window
  covers one run of readings: a GPS gap (more than 5 s between accepted fixes, or a
  re-anchor), a manual pause or a vehicle leg (see "Transport") ends the run, and no
  interval between readings in a window may be longer than the window itself either. A
  missing or untrusted reading inside a run is interpolated across, as a missing fix is.
  Within a run, either edge may fall between fixes: the best is exact for the linear
  model, found as each fix arrives (live and after the session, the same search). Only
  GPS-filtered fixes count; `waterkit-replay` shows the same values. A single fix is
  never a max speed. Auto-pauses do not stop the windows; manual pauses do, as they stop
  distance and time, so a leg the user paused (a trailer, a tow) cannot set a max speed.
  A fix stamped inside a pause but delivered after its resume is still paused (see "GPS
  cleaning", "Fixes and taps").

## Moving time and auto-pause

Moving time is the time between accepted fixes while the session is not paused, except
GPS gaps that are not bridged (see "Distance"): their time is unknown and does not count.

Auto-pause is on by default for kayak, canoe and SUP, and off for sailing,
windsurfing and motorboating, where drifting and waiting for wind are part of the
session.

| Setting | Default |
|---|---|
| Pause when speed stays below | 0.4 m/s for 10 s |
| Resume when speed stays at or above | 0.8 m/s for 3 s |

Between 0.4 and 0.8 m/s the state does not change, so drifting does not flicker
between paused and moving. A confirmed pause is dated back to the first slow fix: the
time and distance since then are removed. A confirmed resume is dated back to the
start of the interval in which the speed first rose: the time and distance since then
are added. The engine records these as `pause` and `resume` events with
`{"auto": true}`.

**Strokes (kayak, canoe, SUP).** Speed over ground is not the only sign of paddling: a
paddler going upstream, holding station in wind or surfing a standing wave can make
less than 0.4 m/s while paddling hard, and a canoe drifting at 0.6 m/s may not be
paddled at all. When the recording has wrist motion, the engine also reads the stroke
rhythm (`PaddlingActivity`, built from the same detector as "Strokes"):

| Rule | Definition |
|---|---|
| Steady stroke rhythm | At least 3 counted wrist cycles in a row (see "Strokes"; cycles the swell gate leaves out do not count), the last two periods within 0.6–1.6× the median of the last six, and the last cycle no older than min(4 s, 2.5 periods) plus one period |
| No pause while it lasts | A slow fix does not start or continue the 10 s pause hold. Once the rhythm stops, the hold runs from the first slow fix after its last cycle, and a pause is dated back there. A GPS gap or a fix without a trusted speed starts the hold again, as for any hold (see below) |
| Resume on it | A rhythm while auto-paused resumes the session at once, whatever the speed, dated back to the start of the interval (between fixes) in which its first cycle fell, at most 30 s back and never before the pause, the current lap or an earlier run of fast fixes. It is never dated back into or across a GPS gap, whose time is unknown: with a gap since the rhythm began (in it or after it), it resumes at the first fix after the last gap. A rhythm whose periods left the 0.6–1.6× range for a few cycles without stopping (a sudden change to a pace more than 1.6 times slower) can let the pause hold run out; when it is steady again it began before the pause, so the resume is dated back to the pause itself, leaving a pause and resume at the same time and no time paused |
| Evidence delay | A cycle (or foot strike, see "Portage") is used at the first fix at least 1 s after the detector confirmed it |

The delay makes live and session detail agree: live, the watch and iPhone hand the
engine what the detector has found before each fix; session detail hands the replay the
whole recording's evidence, and the engine uses each item at the same fix. Motion that
runs up to 1 s behind GPS live still gives the same result, and the recorder holds a fix
back until the motion has been analyzed to within 1 s of it (once the fix is 3 s old, by
its timestamp, it goes at the next fix or the next once-a-second check, so up to about
4 s after it), with any pause,
resume, lap or mark after it waiting behind it (the controls show a held pause or resume
at once), so a late motion callback does too. Motion
more than 3 s late, or a man-overboard press (which marks the latest fix at once), can
still change the live result. At the stop the recorder ends the motion first, closing
the detectors' last bins and settling an axis still waiting for a full window, and only
then releases the fixes still held, so what that finds (strokes in a stretch shorter than
the axis window, a last foot strike) reaches the engine at the same fix as in session
detail; motion that ended more than 3 s before the stop is the case above. Without motion (an older
iPhone recording, or motion unavailable) moving time follows GPS alone, as do sailing,
windsurfing and motorboating. Strokes still count only in moving time, so with this rule
strokes below the pause speed count. The rhythm thresholds are those of the live stroke
rate, except that the rhythm's 4 s limit does not grow with the cadence as the rate's
does ("Strokes"): for paddling slower than a 1.6 s cycle the rhythm ends 4 s plus one
period after the last cycle, sooner than the rate blanks, but still after the next cycle
is due. They are set on synthetic motion and are provisional until real slow-river and
rough-water recordings confirm them. History reads the evidence from a cache
the iPhone keeps beside the trims (never in the recording folder), so the motion stream
is read once per recording and analyzer version.

A manual pause stops all accounting until a manual resume, and auto-resume does not
end it. After a manual resume, accounting restarts from the next fix: the interval
that spans the resume is not counted.

**Transport (kayak, canoe, SUP).** A recording that keeps running after landing can
include a drive: in one real session the car leg added 2.8 km and a 19 m/s (37 kn) max
speed, and auto-resume restarted the session as soon as the car passed 0.8 m/s. Those
fixes are accurate and agree with their positions, so GPS cleaning keeps them. Paddle
sports therefore have a speed limit:

| Setting | Default |
|---|---|
| A vehicle leg is confirmed when every fix stays above | 8 m/s (28.8 km/h, 15.6 kn) for 10 s |
| The hold starts again after a GPS re-anchor or a gap between fixes longer than | 5 s |
| It is dated back to, and ends at, a fix slower than | 0.8 m/s |
| It is never dated back further before the hold started than | 60 s |

No paddle craft holds 8 m/s for 10 s: the K1 200 m world record averages about 6 m/s and
downwind surfski runs peak around 7–8 m/s for a few seconds on a wave. A vehicle leg
starts from a standstill (the paddler has to get out of the boat), so a confirmed leg is
dated back to the last fix below 0.8 m/s, not to where it crossed 8 m/s: the slow start
of the drive is left out too, unless that fix is more than 60 s before the hold started
(in the real session the car took 33 s); then the leg starts 60 s before the hold. A GPS
re-anchor (a tunnel) does not move that fix, so the driving before the gap is left out
too. It is never dated back past the start of the current lap. Moving time, distance, the
max speeds and heart-rate average and max return to their values at that fix, and nothing
counts until a fix is below 0.8 m/s again. With auto-pause on, the session then stays
auto-paused until the normal resume rule applies; with it off, it resumes at that fix.
The engine records the pause, and with auto-pause off the resume, as `pause` and `resume`
events with `{"auto": true, "transport": true}`. An auto-resume at or after the
dated-back start is removed instead of adding a pause. A manual resume ends the leg, like
any pause, so the events always say what is counted (heart-rate zones and strokes read
them); a vehicle still going is confirmed again from the first fix after the resume, and
an auto pause is recorded there. A manual resume inside a leg that is then rolled back
(paused and resumed before it was confirmed) gets an auto pause at the fix after it,
where accounting restarted, so it does not reopen the leg. A manual pause does not stop
the check: a leg confirmed while paused still leaves the max speeds and heart rate, and
any distance and moving time counted since the dated-back start (a pause tapped in the
vehicle before the leg was confirmed). Sailing, windsurfing and motorboating have no
limit. A paddler who really holds 8 m/s for 10 s (a downwind foil, or a fast current over
ground) loses at most the 60 s before the run, the run itself and everything until they
next drop below 0.8 m/s. A slow drive that stays below 8 m/s for more than 60 s after its
last stop keeps that slow part, with a max speed under 8 m/s.

**Portage (kayak, canoe, SUP).** Carrying the boat on foot at 1.2–1.5 m/s is above the
resume speed, and the swinging arm or the step rhythm itself makes regular wrist cycles,
so a 5-minute carry added about 400 m and hundreds of strokes. Walking is found from the
foot strikes in the wrist motion (`FootStrikeDetector`): each step on land sends a short
jolt up the arm, which paddling does not.

| Step | Definition |
|---|---|
| Foot strike | Vertical user acceleration (along gravity), averaged into 40 ms bins and high-passed at 4 Hz; a strike is the top of a jolt above 1.2 m/s², at least 0.3 s after the previous one. The last bin closes at the end of the motion, as the stroke detector's does, so a strike in it counts |
| Walking | 8 strikes in a row 0.42–0.71 s apart (1.4–2.4 steps per second; one missed strike, a double interval, does not break the run, but two in a row do), each of the last 7 intervals within 25 % of their median; it begins at the first of the strikes leading into the 8 strikes that first made the run regular with no gap over 0.75 s (the slowest step, 0.71 s, plus one 40 ms bin), uneven ones included, but at most 30 s (as far as a resume on a stroke rhythm) before them. Longer gaps, a missed strike's included, are never bridged, so jolts such as the paddle knocking the boat once a second are not dated into the walk |
| Confirmed | At a fix with Doppler speed 0.5–2.5 m/s while walking, and not manually paused |
| Ends | At the first fix more than two longest step intervals (1.4 s) after the last strike, plus the evidence delay |

A confirmed portage is left out like a vehicle leg (see "Transport"): moving time,
distance and the max speeds return to their values at the last fix before the first
strike (as the auto-pause accounting left them, when a pause was dated back over that
fix), nothing counts until the walk ends, and heart rate and strokes leave it out. The
engine records the pause as a `pause` event with `{"auto": true, "portage": true}`. With
auto-pause on, the session then stays auto-paused until the normal resume rules (speed
or a stroke rhythm) apply; with it off, it resumes where the walk ended. The strike
threshold, cadence range and run length are provisional: they separate the simulator's
paddling (no strike runs at 30–120 spm) from synthetic walking with 3–4 m/s² jolts, and
real portages have to confirm them. A carry with a much softer step, or one slower than
0.5 m/s, still counts as before.

Hold timers only run on observed fixes. After a GPS gap (more than 5 s between fixes, a
re-anchor or recovery from rejected fixes) or a fix without a trusted speed they start
again, so an unobserved gap can neither pause nor resume a session: two slow fixes 11 s
apart no longer confirm a 10 s pause. A resume also needs at least two fast fixes, so
one fast fix after a 5 s interval does not satisfy the 3 s hold on its own, and it is
dated back to the start of the interval only when that fix had a trusted speed; after an
unknown speed the hold starts at the first fast fix. An auto-pause is never dated back past the start of the current lap,
so closed laps keep their totals.

**Apple Health.** Manual pauses pause the primary HealthKit workout and can interrupt
live heart-rate readings until resume. Automatic pauses and detected transport keep
HealthKit running so the live builder remains available for heart-rate readings.
HealthKit's duration and energy can therefore include automatic pauses. The saved
Health route excludes manual pauses and the backdated automatic intervals. A pause or
resume held behind GPS fixes (paddling, see "Moving time and auto-pause") reaches
HealthKit when the engine reads it, up to about 4 s after the tap: the route's pause
starts or ends at the tap, but HealthKit dates its own pause or resume, and so its
duration and energy, when it gets it. At the stop, the fixes and taps still held reach
the engine and the route first; a pause or resume among them changes only the route,
and HealthKit stays paused or running until the workout ends at the stop. The workout
then reads the automatic pauses before the engine reads the stop, so one still open
leaves the rest of the route out, and heart rate HealthKit delivers while the workout
ends still counts, up to the stop time; a reading delivered after it has ended is left
out of the recording too, so the finish summary and session detail read the same
readings. Changes made to the recording after saving do not update Health.

**After a crash.** When the app that records a session stops and is launched again, on the
watch or the iPhone, the session goes on if HealthKit still runs its workout (formats.md,
"Continuing a recording"). The time the app was down counts as
paused: it is in elapsed time, not in distance, moving time or strokes. Live metrics are
rebuilt by reading the recording through the same engine as session detail, so both agree.
The turnaround alert keeps its budget, its repeats, a snooze and "Heading back", and nothing
already announced is announced again. The user's own wind direction is not in the recording:
the Mark page asks for it again. HealthKit kept its workout running meanwhile, so its
duration and energy include the gap; the Health route leaves it out.

## Session replay

The iPhone replay, the saved track and GPX exports show the analyzer's accepted
positions and usable Doppler speeds. GPS re-anchors, gaps over 5 seconds, resuming
after a pause, and trim cuts break the route and speed chart. The ordinary replay
cursor has no position or speed inside these gaps. Within a segment, speed
interpolation requires valid Doppler readings on both sides. Older tracks without
replay metadata use their recorded GPS until the phone reanalyzes them.

New recordings capture the auto-pause setting and windsurfing planing threshold when
recording starts. The phone and watch replay use those settings for saved sessions,
including after a trim. Recordings made without that snapshot use the sport defaults.
Updating the analysis software can still change the results of a replay.

## Laps

A lap closes on the user's `lap` event or, if the sport profile sets an auto-lap
distance, when distance reaches the next whole multiple of it counted from the last
manual lap. Auto-laps are recorded as `lap` events with `{"auto": true}`. Each lap
reports its start and end time, moving time, distance, and average speed (distance
over moving time). A manual mark splits each credited interval it falls within.
Time and distance are allocated in proportion to the duration on each side of the
mark. The next accepted fix can therefore update the just-closed lap. Rejected
intervals contribute no distance or time. Auto-lap distance multiples start at the
interpolated distance of the last manual mark.

## Paddling replay splits

Kayak, canoe and SUP replay reports successive 1 km splits from the selected track.
Workout laps remain separate. Manual laps and workout auto-laps do not reset the
split counter. The engine's accepted GPS steps and confirmed moving intervals supply
split distance and time. Steps to a new GPS anchor and steps longer than 5 seconds
are left out, matching replay's route breaks. The workout totals can include steps
between fixes more than 5 seconds apart when the GPS filter did not re-anchor.

A complete split ends where accumulated distance crosses 1,000 m, interpolating time
in proportion to distance along the last step. A final positive-distance remainder is
reported as incomplete and ends at the last contributing fix. Average speed is
distance over moving time. The result uses meters and seconds. Format distance and
average speed with the selected sport's display units without changing split boundaries.

Each result exposes its index, completion flag, exact elapsed bounds and contributing
moving ranges. Replay can seek to the lower bound and highlight each moving range
separately, preserving gaps between spans. A middle cut ends the current moving range
but keeps the same split counter. Time and distance from the cut do not contribute.
The bounds use the selected track's clock, including when a trim rebases it. Split
results are computed for replay and are absent from the saved summary.

## Strokes

Kayak, canoe and SUP strokes come from wrist motion (the raw `motion` stream).
`StrokeDetector` is causal and streaming: the watch and iPhone run it live, and
`StrokeAnalysis` runs it over a whole recording afterwards. Tracks do not keep motion,
so post-session strokes need the raw recording.

| Step | Definition |
|---|---|
| Resampling | Samples are averaged into 40 ms bins (25 Hz), whatever the sensor rate. When the time between two samples is at most 0.2 s, any empty bins are interpolated between the bins either side (never held at the last value); a longer gap restarts the filters, the main axis and the rate |
| Signal | Rotation rate (rad/s) and user acceleration divided by 4 m/s² per rad/s, six channels |
| Band-pass | 0.3–3 Hz per channel (second-order Butterworth high-pass and low-pass). Slower paddling lowers the low edge with the cadence (below): the highest of 0.3, 0.2, 0.135 and 0.09 Hz that is at most 0.75 / the cadence, so the cycle's fundamental sits at least 1.33 times above it. It moves only when the cadence asks for an edge more than 10 % past the current one, so a cadence near a boundary does not switch back and forth. All four bands run all the time, so a change of edge has no filter transient. At 0.3 Hz a 4 s cycle's fundamental lost more than its second harmonic, and where the cycle's two halves were of similar size the second counted as a cycle of its own |
| Cadence | The wrist cycle's period, from the autocorrelation of the lowest band: pairs of bins averaged (12.5 Hz), and for each lag up to 8 s the sum over the six channels of x(t) · x(t − lag), which does not depend on the axis, its sign or the watch's orientation. Each lag is averaged with a time constant of 1.5 lags (at least 2 s), evenly over its first products, and divided by the energy averaged the same way, so a faster cadence shows within seconds and a slow one is still averaged over more than a cycle. Every second, the cadence is the first peak from 0.4 s on that is at least 0.8 of the highest, when the highest is at least 0.3, refined with a parabola; a lag counts once it has a second of products, and a peak only once the lags reach 2.2 times its period (or 8 s), since early on half of a slow cycle is the only peak there is. A cycle's second half is weaker in the autocorrelation than the whole cycle, so the first strong peak is the cycle. A cadence more than 15 % from the current one is taken when two estimates in a row agree on it. The cadence stays through rests and sensor gaps. When the axis window goes quiet (below) the autocorrelation starts afresh, as after a gap: kept, the bout before the quiet stretch lasted longest at the longest lags, and the next bout started on one of them (8 s for a kayak's 2 s cycle). While the lowest band is quiet too over 8 s (a rest), no cadence is read, so rocking at rest cannot set it; when only the current band is quiet it is read, since a gentle slow stroke can be quiet on a band picked for a faster cadence. A sudden change to a much slower pace (three times or more, as from 60 to 10 spm, or slower after a rest than before it) splits or misses its first cycles until the cadence follows, about 12 s for a 6 s cycle. Canoe 30 spm, a 4 s rest, then 10 spm can count 1 to 5 of the first five cycles after the rest, depending on the seed and sample rate, as before 1.12.0 |
| Main axis | First principal component of the filtered channels over the last 3 s (for slower paddling 1.25 cadences, to the nearest 0.5 s, up to 10 s: an axis fitted to less than a cycle turns within it, and each turn could move the peak to the other lobe), refreshed every 0.5 s: the eigenvector with the largest eigenvalue of their covariance, by the Jacobi method, so a change of movement plane is always found. A window whose RMS along that axis is below 0.15 (the cycle threshold's floor is 0.25) is too quiet to hold a stroke, and its axis would follow noise: there is no axis until movement returns, checked on every bin. A lobe still waiting for its negative swing when the window goes quiet ends there as a cycle. When movement returns a new axis is fitted to it, and detection runs over the window's bins that waited for it, so the first stroke after a rest counts and is projected the same way at any sample rate. The first axis waits for a full window and, at the start of the motion, for the cadence too (up to 10 s of bins), so slow strokes are not split on the 0.3 Hz band before the cadence moves it; detection then runs over every bin it waited for. A restart or the end of the motion may come first: then it is found from what there is, if the samples since the start or the restart span at least 1 s (first to last sample, whatever the bins' alignment). After a restart the axis is found afresh, and detection runs over the bins that waited for it. PLAN §5 suggests 5 s; 3 s follows a side switch within about a stroke |
| Axis sign | The sign decides which lobe of the wrist cycle is the peak (the other one is a few hundred ms away), so it follows the signal: the projection's long-run skewness is positive. The second and third moments of the six filtered channels are averaged, evenly after a start or restart and then with a 60 s time constant, and each axis's skewness is read from them, so it depends on the axis and the motion, not on the steps the estimates took. A first axis, or one more than about 45° (cosine 0.7) from the axis whose sign was last decided, takes the sign of its skewness. Otherwise it keeps that axis's sign unless the skewness falls below −0.05, which flips it. At the start of the motion the moments leave out the first 0.75 s (the 0.3 Hz high-pass's time constant), the filters' start-up transient: on a nearly symmetric stroke (canoe at 80–100 spm) it could decide the first sign, which the moments flipped a second later, and the peak that moved to the earlier lobe fell within the minimum gap of the last one, so a cycle was lost or added (53 of 768 simulated canoe runs at 20–100 spm, all at 80–100 spm; none since). Not after a gap: there the first sign comes from the window right after it, and without those bins it lost cycles after short gaps (canoe at 80 spm with 0.5 s missing: 4 of the next 5). Third moments grow with the cube of the amplitude, so much stronger motion before (carrying the boat with a big arm swing, or much harder paddling) held the sign for minutes after it, and gentle strokes after a carry were counted on their smaller lobe. When the axis window's movement (RMS over the six channels) has been more than 3 times weaker than the moments' at every axis estimate for a whole axis window, the moments restart from the window's bins, and the axis takes the sign of their skewness (a sign decision). An interval between peaks either side of a sign decision (a turned axis, a flip, or a new axis after a quiet window) is not a period; every decision since the last peak counts, not only the latest. "Either side" is measured from where the previous cycle's lobe rose (that bin included), not its peak: a lobe that rose on the decision's bin, or straddles it, can have its peak a bin after the decision without being on the new lobe. Where the stroke is nearly symmetric (its skewness near zero) and the watch turns, which lobe is the stroke is ambiguous, and recordings of the same paddling (another sample rate or bin phase) can settle on lobes 0.5–1 s apart. That moves stroke times; the count, rate and side don't depend on it, beyond one cycle added or dropped where the lobe changes, and the interval across that change is not a period |
| Cycle | A positive lobe of the projected signal above max(0.25, 0.5 × running RMS (3 s time constant)), ended by a swing below −0.3 × that threshold. The peak time is refined with a parabola through the top three bins |
| Minimum gap | Peaks closer than max(0.33 s, 0.45 × the median recent period, or the cadence when shorter) are one cycle. After a change to faster paddling the cadence follows within seconds, while the periods change only as cycles count |
| Swell gate | A cycle counts only when its lobe is at least 35 % of the median lobe of the last 30 counted cycles. Until 6 have counted, and once none has for 5 minutes, every cycle counts |
| Strokes | Kayak: two per wrist cycle (left and right). Canoe and SUP: one. The wrist cycle is the unit: a kayak blade is not detected on its own, so a cycle paddled on one side only (a run of sweep strokes on one side to turn) still counts as two strokes |

**Stroke rate (SPM).** From the last six cycle periods: the mean, leaving out periods
below 0.6× or above 1.6× their median (a missed or split cycle). An interval longer
than 4 s, or than 1.6 cadences when that is longer (up to 10 s), is a pause and does not
count. When the cadence changes by more than 15 %, periods outside 0.6–1.6 times the new
cadence are left out, so the rate blanks until the new pace has two periods instead of
showing the old one. Live, the rate needs three cycles in a row and blanks once the last cycle is older
than min(that limit, 2.5 periods) plus one period. A fixed 4 s left kayak below 30 spm
(and canoe and SUP below 15) without a rate, and the average just above it read 1–3 spm
high, because only the shorter periods counted. After
the session, the rate over time uses up to four periods per point, and the average is
strokes in counted periods over their total time.

**Swell and chop.** A boat rolling in swell or chop moves the wrist in a regular rhythm
at 0.3–0.8 Hz, which the detector finds as cycles: drifting above the pause speed after
paddling counted 35–96 canoe strokes in 2 minutes. Those cycles are far weaker than
strokes (on synthetic motion a lobe of 0.4–0.7 against 1.9–2.8 for paddling), so the
swell gate leaves them out, live and after the session alike, and they do not make a
stroke rhythm for moving time. A left-out cycle breaks the run of periods, as a pause
does. When a walk is found (by the foot strikes), the cycles from 1 s before it began
leave the gate's reference, however long it took to confirm, and none join it while
walking, so a big arm swing on a portage, even one that starts the recording, does not
shut out gentler strokes after it. The gate keeps every counted lobe of the last 5
minutes, not only the 30 its median uses, so however many arm swings joined the reference
before the walk was confirmed, forgetting them falls back to the strokes before the walk.
The gate leans towards counting:
before the session has paddled every cycle
counts, and after 5 minutes without a counted stroke the reference is dropped, so
paddling much gentler than before (below 35 % of the earlier strokes' lobe) is left out
for at most 5 minutes, and swell during a longer drift counts again. The 35 % and the
5 minutes are provisional and need real rough-water recordings.

**Distance per stroke.** Distance (moving, as above) over the strokes in moving time. Shown in meters
with one decimal, or feet with statute-mile units.

**Sides (canoe, SUP).** Each cycle's mean gravity direction in the device frame (from the
end of the cycle before). The detector remembers up to four paddling orientations, each
with its side, and a cycle takes the side of the nearest one. The first cycle's direction
is side 0. A cycle nearer an orientation of the other side, or more than 40° from every
remembered orientation, is a candidate; three candidates in a row, each within 30° of
their mean, confirm a switch, and those cycles move to the new side. If their mean is
within 40° of a remembered orientation, they take its side; otherwise it is a new
orientation, on the other side from the orientation paddled for the most cycles, and the
orientation used longest ago is forgotten beyond four. An orientation on the other side
from the current one that was paddled for fewer than 10 cycles is forgotten once 10 cycles
have passed without it. A cycle without a gravity direction breaks a run of candidates. A
cycle on an orientation moves it toward the cycle by 0.2 of the way at 0°, falling
linearly to nothing at 40°. Side 0 is the side paddled first:
the watch cannot tell left from right. Side balance is the share of strokes on side 0.

Before 1.12.0 the side toggled at every confirmed switch, against one direction for the
current side that followed every cycle within 40° by 0.2 of the way. Labels are relative,
so one marginal decision (a stretch 40.0° from that direction at one sample rate and
39.9° at another) taken at one rate and not the other swapped every label after it. Now
such a decision changes the labels of the stretch it concerns, and paddling in an
orientation seen before gets that orientation's side again. A new orientation's side does
not depend on the side of the stretch just before it, and a brief marginal orientation is
forgotten once 10 cycles pass without it. This narrows how far a marginal decision reaches
but does not remove it: paddling that comes back near a marginal orientation within those
10 cycles still takes its side, and with three or more orientations far apart (no two-side
labeling fits) which one is "paddled most" can itself hinge on a marginal stretch. Because a cycle's gravity is
averaged from the end of the cycle before, the first stroke after a real switch mixes both
orientations and may stay on the old side. On synthetic switches the switch is counted
live by the fourth stroke on the new side, and after the session every stroke from the
second on is on it.

**Pauses.** A manual pause stops stroke counting, like all other accounting: a stroke
whose time (a cycle's peak, or kayak's inferred second stroke) falls in [pause, resume)
does not count, whenever its cycle is confirmed, and no period spans a pause. Strokes
count only in moving time, like distance: a stroke in an auto-pause (events with
`{"auto": true}`), a vehicle leg (see "Transport") or a portage does not count. After the session
(session detail and `waterkit-replay`) no period spans one either. Live on the watch and
iPhone, the count leaves out strokes in the engine's auto-pauses and vehicle legs so far
(`SessionEngine.autoPausedIntervals`, found as replay finds them), counted as session
detail counts them (`StrokeAnalysis.strokeCount`). Both are dated back when confirmed: an
auto-pause 10 s after the boat slowed down, a vehicle leg up to 60 s before its hold. So
the live count can step down when one is confirmed, and back up when an auto-resume is
dated back, as live distance does. Live, strokes are placed on wall time with the clock
anchors the recording stores, as after the session (see "Clock"), and the last motion bin
is closed at the stop. The live stroke rate is not gated:
it reads the latest cycles and blanks on its own when paddling stops. In a real kayak session the cycles
found while auto-paused were getting in, a stop at the turn, carrying the boat and hand
movements in a car: irregular, with a median period of 1.1 s against 2.3 s while
paddling. They were 20 % of the count, and distance per stroke divided moving distance by
strokes that were not all made while moving. A steady stroke rhythm is moving time
whatever the speed (see "Moving time and auto-pause"), so paddling below the pause speed
counts, while irregular movements in a stop do not.

**Clock.** Detection runs on device uptime, the motion sensor's own clock, live and after
the session, so a wall-clock correction cannot reorder strokes, pauses or the rate's
freshness. After the session, the user's pause and resume events (stored in wall time) are
placed on the uptime clock by walking the clock anchors in recorded order: each event goes
to the first anchor segment, from the previous event's on, where it does not fall before
that event or after the next anchor. Results are then converted to session time with the
anchors, like the motion stream.

**Trims.** Kayak cycles are expanded into their two strokes first, then each stroke is kept
if its own time is inside a retained range. Rates use the cycles inside the retained
ranges, and a period counts only when both of its ends are in the same range.

**Stroke intervals.** For kayak, canoe and SUP, replay groups detected strokes in
chronological order into consecutive sets of 100. Each result has a 1-based index,
stroke count, and completion flag. The first interval starts at the beginning of the
selected recording. Each interval ends at its last counted stroke, which is also the
start boundary of the next interval. A nonempty remainder is shown as partial.
Trimming restarts the count on the selected clock. A middle cut omits removed strokes
and keeps the same counter across the gap. The count follows the stroke pause rules
above, so strokes in an auto-pause or a vehicle leg do not count.

Moving time, distance and route highlights use the same observed steps as distance
splits, clipped to the interval's elapsed bounds. Distance is interpolated linearly
within a step at a stroke boundary. Pauses, cuts and GPS outages separate the moving
ranges. With no observed movement an interval still has a count and elapsed bounds.
The iPhone lists stroke intervals alongside the stroke chart and distance splits.
Selecting one seeks replay to its start and highlights its moving ranges when
available. The intervals are derived from raw motion and are absent from the saved
summary.

**Accuracy.** No labeled paddling recordings exist yet, so the PLAN §5 targets (count
within ±3 %, rate within ±2 SPM) are checked in `StrokeDetectorTests` against
`PaddleMotionSimulator`: synthetic wrist motion with noise, harmonics, per-cycle
amplitude and period jitter, pauses, rate changes, side switches, sensor gaps and 50 or
100 Hz sampling. `SlowPaddlingStrokeTests` covers wrist cycles of 4–6 s (kayak 20–30
spm, canoe and SUP 10–15) at 50 and 100 Hz, with the cycle's halves of similar size
(second harmonic 0.7 and 1.0 of the fundamental) as well as the default 0.35, and a
change from slow to fast paddling and back, a rest between bouts, and a sudden slow-down
(the live rate never shows the old pace). On a wider synthetic grid (kayak 18–140 spm,
canoe 9–90, SUP 10–30, harmonics 0.35, 0.7 and 1.0, five seeds, both rates) every run
counts within 2.2 % and the average and live rates are within 1 spm. Before 1.12.0, at 0.3 Hz and a 3 s
axis window with a 4 s pause, those slow cycles counted up to twice and had no rate.
Labeled real sessions still have to confirm them:
`FixtureAccuracyTests.labeledPaddlingRecordingsMeetStrokeThresholds` scores every
labeled paddling fixture on session detail's path (its selection, with strokes in moving
time only), and is skipped while none is in the fixture set. Labels list every stroke a
person confirmed and the stretches that are not paddling; the count and rate are derived
from them (fixtures/README.md, "How to label a session"). `scripts/label-strokes` drafts
them from the detector and writes a local page to review them.

**Known limits.** Rules that fixed the cases below in the cycle rule lost strokes
elsewhere (a stroke with a short, gentle recovery, a completed stroke where the samples
stop, alternating strong and weak strokes), so the cycle rule stays as above and these are
known. `StrokeWaveformSweepTests` holds the first three and the late start as known
issues on exactly the cases they fail, at 50 and 100 Hz, so a change that fixes or widens
one shows.

- A single wrist cycle between rests that starts and ends in the phase of its larger
  lobe (the irregular movements of a stop) counts twice, about 1.8 s apart: that lobe is
  cut in two, one part at each end, and the last part counts too. In an auto-paused stop
  this does not reach the strokes the app shows, which count in moving time only; the
  detector's own total, which nothing shows, has them twice. In moving time they would
  count twice.
- Where a recording stops after such a cycle, it counts once only when it stops 0.1–2.6 s
  after the stroke: stopped at the stroke or before (up to about 0.3 s after the lobe's
  peak, which comes first), the lobe has not swung back and counts none; stopped 2.7 s
  or more after it, twice, as above.
- A J-stroke's pry that swings the signal below the hysteresis level between it and the
  drive counts as a stroke of its own, and once one has, the short periods it made keep
  the next ones in. On synthetic canoe strokes (pry 40–70 % of the drive, 0.3–0.6 s after
  it, drive pulses σ 0.1 and 0.12 s) that happens only at 30 and 40 spm with the pry 0.45
  or 0.6 s after the drive: 28 of those 48 cases count extra strokes, up to twice as many
  (a pry of 0.65 of the drive 0.52 s after it at 30 spm: 20 strokes for 10 at 100 Hz, 12
  at 50 Hz). Every drive still counts, and the swell gate keeps or leaves out the pry by
  its own rule. At 20 spm, or with the pry 0.3 s after the drive, every stroke counts once.
- A jump of more than twice the pace can merge the first one or two faster strokes into
  one cycle before the cadence follows: SUP 20 to 50 spm counts 90 of 92 at 100 Hz and 91
  of 93 at 50 Hz.
- On a nearly symmetric stroke, a recording that starts a fraction of a second before or
  during the first stroke can gain or lose a stroke at the start: where it starts moves the
  first decision of the axis's sign. In a synthetic late-start sweep (canoe at 80, 95 and
  100 spm, starting 0–1 s into the paddling in 0.05 s steps, 16 seeds, 50 and 100 Hz),
  386 of 2016 runs are off, almost all by one stroke (95 spm, 50 Hz, started 0.28 s in: 93
  of 94; 100 spm with a weak second harmonic, 100 Hz: 99 of 100).
- Quiet before paddling can add one or two strokes: the filters' start-up settling starts
  with the first sensor data, not the first stroke. On synthetic canoe strokes at 80 spm
  after 12 s of quiet, 5 of 16 runs count 81 or 82 strokes for 80.

**Sample rate.** The detector finds the same strokes at 50 Hz as at 100 Hz:
`StrokeRateInvarianceTests` decimates and time-shifts synthetic paddling (with rests,
side switches and heavy noise) and checks that the strokes agree, and the fixture checks
also run on every 100 Hz paddling fixture decimated to 50 Hz. When the watch turns on the
wrist the two rates may pick different lobes of a nearly symmetric stroke (see "Axis
sign"), so there the tests compare what the user sees: the count within 3 cycles or 1 %,
the average rate within 1 spm, and the side of at least 98 % of the strokes. A stretch
whose orientation is on the edge of a side switch may be a switch at one rate and not the
other; `StrokeSideTests` checks that only that stretch's sides differ. Before 1.12.0
the axis kept the sign of the first axis, which was arbitrary: in a real kayak recording
decimated to 50 Hz, only 17–40 % of the cycles stayed within 40 ms, the rest on the
other lobe about 450 ms away, and strokes in moving time differed by up to 1.4 %. Now
about 97 % stay within 40 ms, and strokes in moving time are within 0.11 % and the
average rate within 0.05 spm of the 100 Hz figures. The recorder samples motion at 50 Hz
since.

## Sailing maneuvers

Session detail's Moments section lists tacks and gybes. It starts from a
wind-from direction (degrees clockwise from true north): the one the user enters, or
else the track's own estimate (below), moved by persistent shifts the turns show
(below, "Wind shifts"). Without either, it asks for a direction. An entered direction is
saved with the session and used for its saved track.

With a direction, replay looks for a sustained course change across the wind axis with
a Doppler speed dip. An upwind crossing is a tack and a downwind crossing is a gybe;
with only the wind's axis known (below) they are listed as "Tack or gybe".
Each retained span is analyzed independently. Pauses, GPS gaps and unreliable course
or speed interrupt the evidence within a span. A reported course uncertainty greater
than 20° also interrupts the evidence.

**Light air.** A fix needs 0.5 m/s for its course to count. A slower fix, down to
0.2 m/s, does not interrupt the evidence when a fix with a course follows within
10 s of the last one (a light-air tack): its speed counts toward the speed dip, VMG
and the tack totals, its course is interpolated along the shorter arc between the
fixes either side, and its own course and course uncertainty are not used. A longer
or slower stop (in irons, a capsize) still interrupts the evidence. These two limits
have not been checked against light-air recordings yet.

| Rule | Value |
|---|---|
| Course | The receiver's course, median of three to remove single-fix spikes |
| Turn | More than 60° and less than 180°, crossing the axis, at most 20 s from the approach leg to the departure leg, at most 20° of counter-turn, at most 45° between consecutive fixes |
| Legs | At least three fixes over 3 s within a 12° band, either side of the turn |
| Speed dip | The lowest speed in the turn at least 10 % below the slower leg's mean |
| Dead-run gybe | Only when the wind's side is known (entered, or chosen by a forecast). A turn of 60° or less across dead downwind counts when 10 s legs either side (12° band) have mean courses 8–30° from dead downwind on opposite sides, more than 20° apart, with the usual dip and 20 s limit |

The 10 % dip has not been checked against labeled recordings: a well-rolled tack at
1 Hz may lose less, and is then missed. Dead-run gybes without a dip are not counted,
since GPS course alone cannot tell them from heading up on the same gybe or from
sailing by the lee; a 10 s leg either side keeps wave wobbles out. Their thresholds
have not been checked against labeled recordings either.

Each maneuver reports:

| Value | Definition |
|---|---|
| Time | The estimated wind-axis crossing, interpolated between fixes |
| Duration | Approach-leg edge to departure-leg edge, s |
| Speed loss | 1 − lowest speed in the turn ÷ the approach leg's mean speed, % |
| Turn angle | Between the approach and departure legs' mean courses (3 s each), degrees |

Each result highlights the detector's approach-to-departure bounds and moves the replay
cursor to the crossing. Both use the displayed selection's clock.

## Sailing wind and VMG

**Wind estimate (PLAN §5).** Sailing time is binned by course over ground: 5° bins,
each fix weighted by the time to the next fix (at most 5 s), only at 1.0 m/s (about
1.9 kn) or faster and with the same run breaks as maneuvers (bridged light-air fixes
are left out). A course's mass is the time within ±12.5° of its bin.

1. **Legs.** Each local maximum of the time within ±7.5° of a bin is moved to the
   time-weighted circular mean of the courses within ±12.5° (twice, so it settles on
   the mode, and a reach 15° away does not pull it); legs within 5° are merged. A
   leg's time is its mass.
2. **Candidate axes.** Every pair of legs whose mean courses are 70–110° apart (with
   5° either way for noise), each with at least 20 s and both together at least 60 s,
   is a candidate. Its axis is the direction midway between the two legs. Other legs
   with at least 20 s whose courses lie 15–62.5° from the axis's other end support it:
   gybing legs when the pair is a beat, beating legs when it is a run.
3. **Choice.** Courses can fit more than one axis (a beat and a run 90° apart fit
   both ways), so the turns vote: each turn found without a wind (below, "Wind
   shifts") votes for the axes within 15° of its direction. Tacks and gybes dip in
   speed across the true axis; bear-aways and round-ups at marks rarely dip below the
   slower leg's speed, so they rarely vote. Among the axes whose legs (pair and
   supporting) explain at least half as much time as the best, the one with the
   highest explained time × (votes + 1) wins.

The legs fix the wind's axis, not its side: two legs 90° apart are as consistent with
beating as with gybing downwind. A prior picks the side, the Apple Weather direction when
the user has fetched it (or the user's own direction), but only when it lies within 60°
of one end of an axis (and so at least 120° from the other). With such a prior only
the axes it agrees with are candidates, and each one's time is weighed by how close it
is (1 at the prior, falling linearly to 0.01 at 60°), so it also chooses between axes
the courses cannot tell apart without overruling much stronger track evidence. A forecast further from both ends of every axis is inconclusive and
decides nothing. Without a side (no prior, or an inconclusive one) the estimate is
reported as an axis, and the analysis uses the pair's bisector (as if the two legs
were upwind) only to find axis crossings: the apps then never say upwind or downwind,
tack or gybe, or starboard or port, and show one maneuver count, |VMG| along the axis
and the angle to the axis. A direction the user enters is saved with the session and
taken as resolved. Saved tracks use the entered direction or the estimated
axis. Apple Weather can resolve the side for the iPhone's local comparison.

**Light-air estimate.** When the courses at 1.0 m/s or faster give no estimate, the
same rules run on the courses at 0.6 m/s (about 1.2 kn) or faster. Such an estimate is
marked light air and its confidence is capped at 0.5: course is noisier when slow, and
no light-air recording has checked it yet.

**Axis confidence** is the share of sailing time on the legs the axis explains (pair
and supporting), scaled by min(1, shorter pair leg's time ÷ 120 s). When another axis
explains at least 85 % as much time, or the votes chose an axis that explains less
than the best (both comparisons use prior-weighted time when there is a prior), it is also scaled by (v + 1) ÷ (v + w + 2), where v is the chosen
axis's turn votes and w the best other axis's: 0.5 with no turns to decide.
It rates the axis only, not the side, and is a heuristic for whether to show the
estimate, not a probability. **Axis uncertainty** (±) is the mean circular standard
deviation of the courses within ±17.5° of each of the pair's legs, at least 2.5°.

**Wind shifts.** One direction for a whole session misses tacks after a big persistent
shift: the legs no longer straddle the old axis. The analysis therefore follows the
wind through the session from its turns. A turn is found without a wind with the same
rules as a tack or gybe (more than 60° and less than 180°, legs, counter-turn, step and
speed dip) except the axis crossing; its direction is midway between its legs' mean
courses on the arc it turned through, which is the wind for a tack and downwind for a
gybe. Starting from the entered or estimated direction:

| Rule | Value |
|---|---|
| Sample | Each turn's direction as an offset from the starting axis (either end), ignored beyond 70° (most likely a mark rounding) |
| Confirmed | A sample within ±10° of the starting axis counts; otherwise it needs a neighboring sample (the turn before or after) within 15°, or, when the start is the estimate (not a direction the user entered), a candidate axis of the course histogram (two sustained legs, step 2 above) within 15°. A lone sample with neither is ignored, and so is an oscillation that swings back each tack unless sustained legs back each swing |
| Regime | Consecutive confirmed samples within 15° of each other |
| Local offset | The median of the confirmed sample and up to two confirmed samples either side in the same regime; within ±10° it is taken as no shift |
| Between turns | The offset is interpolated linearly in time; before the first and after the last confirmed turn it is held |

Maneuvers, VMG and the tack totals use the local wind. A limit: without a direction
the user entered, a mark rounding with a speed dip between two sustained legs looks
like a lone tack in another wind and is counted as one. The reverse holds with an
entered direction: a lone tack after a persistent shift, with no second turn in the new
wind to confirm it, is ignored as a sample, and if its legs no longer straddle the
entered axis it is not counted. The session's direction stays
the one shown (the estimate, or the user's). When a shift is found during a leg, the
interpolation spreads it between the turns either side, an approximation. Shift tracking
has been checked on synthetic persistent and oscillating shifts only; how it behaves
on real races still needs labeled recordings.

**Accuracy.** No labeled real sailing recordings exist yet. `SailingWindTests` and
`SailingWindReviewTests` check the PLAN §5 targets (wind within ±10°, ≥ 95 % of
maneuvers found, < 5 % false positives) on synthetic beats and downwind runs with
course noise, uneven tacks and directions across north; a beat next to a reach; a
one-sided beat followed by a run; windward–leeward laps; a 60° persistent veer;
oscillating shifts; light-air tacks; and dead-run gybes, with hand-computed VMG and
tack totals. Real labeled sessions still have to confirm them.

**VMG.** True wind angle (TWA) is the wind's direction relative to the course over
ground, positive with the wind over the starboard side (starboard tack). VMG =
Doppler speed × cos(TWA): positive upwind, negative downwind.

| Value | Definition |
|---|---|
| Upwind VMG | Time-weighted mean VMG while \|TWA\| < 80°, m/s |
| Downwind VMG | Time-weighted mean of −VMG while \|TWA\| > 100°, m/s |
| Pointing | Time-weighted mean \|TWA\| while upwind, degrees |
| Starboard / port tack | Time and Doppler distance (mean speed of each interval × its time) with TWA > 0 / < 0 |
| VMG along the axis | Time-weighted mean \|VMG\| while not reaching, m/s: the same whichever side the wind is on |
| Angle to the axis | Time-weighted mean of min(\|TWA\|, 180° − \|TWA\|) while not reaching, degrees |

These use the intervals between consecutive fixes in a run, with each interval's mean
speed and its first fix's course against the local wind at that time, at most 5 s
long. Every interval of a run counts, however slow, so light patches do not bias the
means toward the faster time; time below 0.5 m/s (outside a bridge) is not in any run
and is left out. Intervals that touch a maneuver's approach-to-departure range are left
out. Reaching (80–100°) counts toward the tack totals but neither VMG.

**Live.** The watch and iPhone run the same rules over the engine's accepted fixes so
far (raw course, as after the session), with the same run breaks and light-air
bridges, including a gap of more than 5 s between accepted fixes. Every 10 s they find
turns in the observations since a minute before the previous scan, re-estimate the
wind (without a prior, so only its axis is known) and its shifts, and look for
maneuvers in the same observations. The kept axis follows the estimate while it stays
within 10°; a different axis replaces it only after winning six refreshes in a row with
at least 10 % more time on its legs, or with more than twice the shown axis's turn
votes and a score (time on its legs × (votes + 1)) at least 10 % higher, so two
near-equal axes cannot alternate (a first
estimate from 1.0 m/s courses replaces a light-air one at once). Every observation is
rescanned when the wind has moved more than 10° since the last rescan (at the turns,
or the starting direction), at most once every 5 minutes. When the session stops, the
turns, the estimate and the shifts are recomputed over everything exactly as session
detail does, and the maneuvers are found again over every observation, replacing those
counted live (when the whole session gives no estimate, the live wind and its maneuvers
are cleared, as in session detail). The final count therefore matches session detail's without a user direction
or forecast, and a turn completed after the last refresh still counts. During the
session a turn once counted is not removed, so the count can drop at the stop. This
happens when a turn was counted against an axis the whole session does not support, such
as a dipping mark rounding that briefly outvoted it. The estimate appears once both legs have their
time, which on a beat is shortly after the first tack. The live page shows the axis at
the current local wind (both ends, and a line rather than an arrow), |VMG| from the
current speed (3 s mean) and smoothed course, the angle to the axis, and the total of
tacks and gybes. Live has no dead-run gybes (its side is never known). Manual pauses,
GPS anchors and unreliable course break the runs. After the session the analysis is
one pass over the selection.

`waterkit-replay` prints the wind axis, the maneuver count and VMG along the axis for
sailing recordings (it has no prior).

### Apple Weather

The iPhone fetches hourly modeled wind only when the user taps “Compare with Apple
Weather” in a sailing session. The button discloses that the request shares the
approximate area and hourly time range with Apple. The mean position of the selected
fixes is snapped to a 0.1° × 0.1° grid (about 11 km per side at the equator).

The speed is the mean in m/s, and direction is the speed-weighted circular mean in
degrees true, measured from where the wind comes. It samples available values from
the hour before the start through the hour after the end, using WeatherKit's hourly
history from August 1, 2021. Cached observations are reused by grid cell and hour.
Offline or on error, the detail keeps the track's own estimate and offers to try again.

## Start line

`StartLine` in WaterKit (`Stats/StartLine.swift`), shown on the sailing countdown screens.
Not for navigation: the GPS is on the wrist or phone, a few meters from the bow.

- **Pings.** Pressing Pin or Boat averages the fixes from 3 s before to 2 s after the
  press with accuracy ≤ 15 m; it needs at least two. Each fix is first moved to the press
  time along its own Doppler speed and course (not below 0.3 m/s, where course is
  noise), so a boat sailing past the pin pings where it was at the press. The average is
  weighted by 1/accuracy² on the unit sphere. Too few fixes: the ping fails (a failure
  buzz). The pin is the port end, the boat (committee) the starboard end, looking from
  the pre-start side.
- **Line.** Ends 10 m – 5 km apart. The whole line is kept for 6 h after its last ping
  (checked at each countdown start, every read, every ping and the gun; a ping after
  expiry drops the old end rather than reviving it), so later races off the same line
  reuse it. Saved ends are used again only once a fresh (≤ 5 s old by the countdown
  clock) and accurate (≤ 25 m) position is within 2 km of them; until then they are
  neither shown, checked nor recorded. Farther away they are ignored for that countdown
  but kept. The line in use is recorded with the session (`linePing` events,
  docs/formats.md).
- **Distance to the line.** Perpendicular distance to the line's great circle, exact on
  the spherical Earth used by `Geo` (no local projection, so it holds across ±180° and
  near the poles). Positive on the pre-start side (right of pin → boat), negative when
  over. "Outside ends" when the foot of the perpendicular lies beyond either end.
- **Time to the line.** Distance ÷ the velocity component towards the line from the
  current Doppler speed and course. None when over, not closing, or below 0.3 m/s.
- **Time to burn.** Countdown time left − time to the line: positive is early, negative
  late. The countdown shows the magnitude alongside “Burn” or “Late”, so a boat
  three seconds late sees “Late 0:03”.
- **Bias.** With a wind estimate, degrees the line is off square to the wind at its
  middle, and which end is upwind (favored); within 2° it is square. The countdown's
  estimate comes from its own sailing (the course histogram of "Sailing wind and VMG"),
  which knows only the axis; the wind is then taken from the course side of the line.
  Bias stays blank until the countdown collects a 70–110° leg pair with at least 20 s
  on each leg and 60 s combined. Short countdowns and reciprocal reaches along the line
  often provide too little evidence.
- **Countdown clock.** Times during the countdown are unix seconds derived from the
  monotonic clock through one anchor taken at the countdown's start. A fix's time is its
  age on arrival subtracted from its arrival on that clock, so a device clock change
  cannot make an old fix look fresh or move the gun.
- **OCS.** The gun is the countdown's deadline (moved by a sync) on that clock, however
  late the app handles it. The newest fix stamped at or before the gun (0.25 s
  tolerance) and at most 2 s older is moved to the gun along its Doppler speed and
  course (from 0.3 m/s). A projected fix within its GPS accuracy of either side of the
  line is "Possibly OCS", regardless of the heading. Farther over the line is
  "OCS: return". The position is measured at the GPS receiver.
  No such fix: "OCS unknown", never a silent all-clear. A ping still being averaged at
  the gun is finished first with the fixes it has; one that fails then, or failed in
  the 15 s before the gun, is reported on the session screens. An over warning clears
  when a recorded fix is behind the line by more than its accuracy, when dismissed, or
  5 minutes after it appeared (on a timer, with or without GPS). Start now skips the
  check.

## Motorboating

- **Trip:** the session's distance (above), shown in nautical miles by default.
- **Log total:** live, the trip plus every saved motorboat session on the iPhone, leaving
  out the session in progress and any recording still being written; in session detail
  ("Log to date"), the trip plus every saved motorboat session whose recording started
  before it. Order uses the original recording start, so trimming never changes it.
- **Engine time:** moving time made of intervals whose mean Doppler speed (the mean of
  the two fixes' trusted speeds, or the one known) is at least 1.0 m/s (about 1.9 kn).
  It follows the same pauses, auto-pause roll-backs and GPS gaps as moving time, so it
  never exceeds it. It is not stored in the session summary.
- **Trailer and road legs** are not detected automatically. A speed limit like paddling's
  "Transport" cannot tell a trailer at 20 m/s (39 kn) from a fast RIB, and a false
  detection would erase the run and everything after it until the boat next stopped.
  Pausing during the drive, or trimming it afterwards, leaves it out of the trip,
  engine time, fuel and the max speeds.
- **Time without speed:** moving time made of intervals with no trusted Doppler speed at
  either fix: the reading is missing, or less accurate than the 2 m/s limit in "GPS
  cleaning". The engine cannot tell running from idling there, so it is neither engine
  time nor idle time. It follows the same pauses, roll-backs and GPS gaps. A bridged gap
  has a trusted under-way speed at both ends, so it is always engine time.
- **Fuel (estimate):** `(burn under way × E + max(burn under way, idle burn) × U +
  idle burn × I) / 3600`, with times in seconds and rates in liters per hour, giving
  liters, where `E = max(0, engine time)`, `U = max(0, min(time without speed, moving
  time − E))` and `I = max(0, moving time − E − U)`.
  Time without speed is charged at the higher of the two rates (usually the under-way
  one) so that an estimate that cannot tell does not run short; the screens say how
  much time that was. Users enter rates in liters or US gallons per hour (1 US gal =
  3.785411784 L); they are stored as L/h, and the estimate is converted to the user's
  unit for display only. Idle defaults to 0. Without an
  under-way rate there is no estimate. It is always labeled an estimate.
- **Known limits of the fuel estimate:** it has two rates, not a curve, so drifting with
  the engine off at 1 m/s or more counts as under way, and running tied up counts as
  idle (or nothing, if auto-pause removed that time). Session detail applies today's
  rates to a saved trip, so changing a rate changes old estimates. Time the engine
  leaves out (a GPS gap that is not bridged, fixes the GPS filter rejected) is not
  moving time and burns nothing in the estimate.

## Windsurf speed categories

Windsurfing sessions track the speedsurfing categories from PLAN §5, live on the watch
and phone and again in session detail. Both run the same streaming code over the
engine's accepted fixes, so the results match. Every category uses Doppler speed,
never position changes; position is used only for alpha's start-to-end check. They
are personal bests, not certified GPS-TC records: MadeGood follows the speedsurfing
conventions but not their device, quality and review rules.

Speed is linear between fixes, so Doppler distance over a span is the trapezoid
integral of speed. Only trusted Doppler readings count (see "GPS cleaning"). A span may
start and end between fixes, and every best is exact for this model (alpha's end is at a
fix, see below). A span never crosses a GPS gap (more than 5 s between fixes, or a
re-anchor), a manual pause, a vehicle leg or a removed interval, nor an interval longer
than its own window (the 2 s window: 2 s). Exact ties keep the earlier span.

**Runs.** As in the speedsurfing rules, a run is sailing in one direction, and a new
run begins after a turn or a stop:

- **Heading.** A run's heading is the mean course over ground of its first steady
  stretch: at least three fixes over 3–5 s within a 12° band, the same stable leg the
  gybe detector uses. Courses count only when reliable (accuracy 20° or better, if
  reported, and 0.5 m/s or faster). Until it settles, for instance while still turning
  out of a gybe or getting going, a run has no heading.
- **Turn.** A run with a heading ends at a fix whose course is more than 60° off it (the
  gybe detector also needs more than 60° between its legs), unless the next reliable
  course is back within 60° (a one-fix spike). Fixes without a reliable course in
  between neither confirm nor cancel it; a stop confirms it. Either way the next run
  starts at that fix, so the turn is the start of the run after it.
- **Stop.** A fix under 1 m/s (about 2 kn) ends the run there.
- **GPS gaps** (more than 5 s between fixes), re-anchors, manual pauses, vehicle legs
  and trim cuts stop every span, but not the run: after one, the run carries on while
  the course stays within 60° of its heading. Nobody saw what happened in between, so
  it never makes one run count twice.

Without course data, only stops separate runs, and there is no Alpha.

| Category | Definition |
|---|---|
| 2 s | Best 2 s mean speed: the session's max 2 s speed |
| 10 s | Best 10 s mean speed: the session's max 10 s speed |
| 5 × 10 s | Mean of the best 10 s of each of the five fastest runs: one window per run, wholly inside it. Blank until five runs have a 10 s window |
| 100 m, 500 m, nautical mile | Distance over the shortest time to cover 100 m, 500 m or 1852 m of Doppler distance |
| 1 hour | Doppler distance in the best 3600 s window, over 3600 s, including slow stretches |
| Alpha 500 | The fastest out and back through one turn: 250–500 m of Doppler distance (the 250 m minimum is the one GPSResults and GP3S use), ending within 50 m of its start. Details below |

The 2 s, 10 s, 100 m, 500 m, nautical mile and hour may include turns.

**Alpha 500.** A span qualifies when:

- it starts on the steady part of one run (at or after its first steady stretch, up to
  the turn) and ends at a fix in the next run, which began with a turn from it (not a
  stop or a gap). A start at the turn itself counts only when starts just before it also
  qualify (more than 1 µs before it, beyond rounding), so when no qualifying span reaches back before the turn (for instance after a
  GPS gap there) there is no alpha;
- that next run settled on a heading at least 120° from the one before, within 20 s of
  the turn (the gybe detector's longest turn). A full circle, or a turn that ends up
  running the same way, never qualifies;
- the end fix is still on that run's heading, not turning away again (so a loop never
  scores partway into its second turn);
- its Doppler distance is 250–500 m, and its start is within 50 m of the end fix.

The score is the span's Doppler distance over its time. The end is at a fix, so the 50 m
check is against a recorded position; the start may be anywhere, its position
interpolated between fixes (the short way round across the antimeridian) and measured
on a local flat projection (within millimeters of great-circle distance at 50 m). It may
start at a GPS re-anchor, where position jumped, but not before it; when the anchor fix
has no speed, at the first reading after it. GPS cannot tell a gybe from a tack without
the wind; coming back within 50 m after a reversal on a reach is a gybe in practice. The
50 m check ignores position uncertainty, so a borderline alpha can change with GPS noise.

As for the max speeds, auto-pauses do not stop the categories; manual pauses and GPS
gaps do. `waterkit-replay` reports the same values, computed over the engine's accepted
fixes. Sessions analyzed before analyzer version 1.11.0 used fix-ended windows, five
10 s windows that could come from one run, and an alpha of exactly 500 m without a
turn; they update when re-analyzed.

**Planing time** estimates time above the user's Windsurfing → Planing speed
setting (default 5 m/s, about 9.7 kn). The setting syncs between iPhone and Watch and
is stored in m/s. Speed is linearly interpolated between consecutive accepted,
trusted Doppler readings (see "GPS cleaning"). A run must stay above the threshold for
at least 3 s, and the whole run counts once it qualifies. The 3 s minimum filters out brief spikes
without a second speed threshold. Manual and auto-pauses, cuts, GPS re-anchors,
gaps over 5 s, and fixes without usable speed break a run. The percentage is
of active time with usable Doppler intervals, including observed time below
the threshold. It is blank without usable intervals. iPhone detail uses the
current setting, including for older sessions and trims. The Watch summary
uses the setting from the start of the recording.

**Estimated gybes** reuse sailing's course-over-ground detector, including its
stable approach and departure legs, with three windsurfing differences: no speed dip
is needed (a planing gybe keeps its speed), consecutive fixes may be up to 90° apart
with the fixes either side of the crossing up to half that step from the axis (a carve
at 1 Hz), and turns may be up to 240° (sailing uses 180°), since a gybe from an upwind
reach can take the longer arc.

With a wind-from direction (an API option; the apps do not pass one yet) only turns
across its downwind axis count. Without one, the two dominant headings may be 65–170°
apart in the course histogram, measured between their mean courses. They must account
for at least half of the course time observed at 3 m/s or faster. The detector checks
both possible ends of the wind axis. If turns cluster around just one end of the axis,
that end is assumed downwind and those turns count. The count is blank when there is
too little evidence for the axis or qualifying turns cross both ends. Without a
direction this assumption counts an upwind tack as a gybe, and turns on other headings
or between reciprocal reaches (180° apart, no axis) are missed.
The count is independent of the user's planing threshold and has been checked
against synthetic tracks.

## Start countdown and distance alerts

These are cues, not metrics, but they follow fixed rules:

- **Start countdown** (per sport: off, 1, 3 or 5 minutes): recording starts when it
  reaches zero; the countdown itself is not part of the session. Haptics mark each
  whole minute and each of the last 10 seconds. **Sync** rounds the time left to the
  nearest whole minute, for matching a race start signal; with under 30 s left it
  starts at once.
- **Distance alert** (per sport: off or every 0.25, 0.5, 1, 2, 5 or 10 distance units):
  fires each time the session distance passes a whole multiple of the interval. A
  recalculation that lowers the distance never repeats an alert, and a jump past
  several multiples alerts once.
- **Spoken cues** (per sport, all off by default; `SpokenCueSettings`): any of *on each
  lap*, *at each distance alert* and *on a timer*, every 1, 2, 5, 10, 15 or 30 minutes
  of session time (`elapsed`, pauses included). A lap or distance alert cue adds speech
  to that event's haptic, which stays as it is; a timed cue is speech only. The distance
  alert cue needs a distance alert: without one it never fires, and Settings shows "Set a
  distance alert first" on it while keeping the setting. Each cue says the sport's
  headline values in the sport's display units, rounded as on screen without trailing
  zeros (`SpokenCue.text`):
  - every sport: distance, then current speed; motorboating calls the distance "trip";
  - kayak, canoe and SUP add the stroke rate ("62 strokes a minute");
  - sailing adds VMG once there is a wind estimate;
  - windsurfing adds the 10 s best ("ten second best 23.1", without the unit just said
    with the speed).

  Sailing with a windward mark also speaks a layline cue when any of these is on (see
  "Windward mark and laylines"); it follows the same gap and blockers.

  A lap cue leads with the lap it closes ("Lap 2, …"), a timed cue with the session time
  in whole minutes ("1 hour 5 minutes, …"), and a distance alert cue says the milestone
  reached instead of the live distance: "2 kilometers, 7.4 kilometers an hour, 62
  strokes a minute". Values not known yet (no speed, stroke rate or wind) are left out.
  A negative value (VMG away from the wind) is said with "minus": "VMG minus 2.3 knots".
  A cue within 10 s of the last one spoken is dropped (`SpokenCueGate.minimumGap`), so a
  lap pressed at a distance alert says one sentence; timed cues are skipped while
  paused, and like distance alerts a gap (the app suspended) gives one cue, not a burst.
  Nothing is spoken, and the cue is dropped rather than queued, while a start countdown
  runs, a man-overboard mark is active, or one of the iPhone's anchor alarms (drift or
  GPS loss) is due or sounding. One of them starting mid-cue cuts the cue off at its next
  word; a MOB press cuts it off at once and lets no cue start until its mark is set, and
  End stops it. A new cue cuts off one still speaking, except that a safety cue (the
  turnaround alert's "Turn back", see "Turnaround alert") is never cut off by a routine
  one: the routine cue is dropped, and a dropped cue does not count as spoken
  for the 10 s gap. Only the device that records speaks: the
  iPhone stays quiet while mirroring a watch session.

  Audio (`CueSpeaker`): cues duck other audio and play through headphones such as
  AirPods when connected, otherwise the device speaker. The watch skips cues on its
  speaker while water lock is on (headphones still get them). The iPhone cannot read
  its Silent mode, and audio that follows it is also silenced while the phone is
  locked, so cues play in Silent mode too; the per-sport setting turns them off.
  Settings has "Play a sample cue", which speaks a made-up cue in the sport's units
  (`SpokenCue.sample`) through the same speaker and blockers, to check volume and the
  route on shore. It is off while the device records or counts down to a session, so a
  sample never cuts off a live cue.

- **Run callouts** (windsurfing, off by default; `SpokenCueSettings.runCallouts`,
  `RunCallouts`): at the end of each run, a haptic and a sentence with the run's top
  speed and the session's 10 s best as of the run's end, in the sport's speed unit: "Run
  7, top 24.8 knots. Ten second best 23.1." The runs are the speed categories' own (see
  "Windsurf speed categories", "Runs"), found live by the same tracker session detail
  replays, so a run ends at a stop (a fix under 1 m/s), or at a turn once the next
  reliable course confirms it; a one-fix course spike, a GPS gap or a manual pause does
  not end it. A turn's callout therefore comes at the next reliable course after the
  turn (or the next stop).
  - **Top speed** is the run's best 2 s, wholly inside the run, with the session max
    speed's rules and arithmetic: the run that holds the session's best 2 s says exactly
    that value.
  - **Which runs.** A run is called out when it has a 10 s window inside it (as for
    5 × 10 s) and its top reaches the Planing speed setting (default 5 m/s, about
    9.7 kn), so getting going, slogging and a fall stay quiet. Called-out runs are
    numbered from 1 in the session. The run still going when the session ends has no
    callout.
  - **Each run is judged on its own span.** A turn is confirmed a fix or more after it
    (several, while the receiver reports no course), and the next run may set a best in
    the meantime; that best is the next run's, never this one's. So a run is a new best
    when its top beats the session's best 2 s from windows that ended by the run's
    start, or when the session's best 10 s from windows that ended by the run's end beats
    the one from windows that ended by its start. The ten second best said is that
    best as of the run's end. A 10 s window ending inside a run (one across the turn
    before it included) is that run's, so each rise counts once. The first run called out
    has no session best to beat. A new best plays a distinct haptic (watch: success
    instead of notification; iPhone: a success notification instead of a medium tap) and
    the sentence names which best, next to its number: "New top speed. Run 8, 27.2
    knots. Ten second best 23.1.", "Run 9, top 25 knots. New ten second best, 24.4." or,
    for both, "New top speed and ten second best. Run 10, 28 knots. Ten second 25.2."
    Bests from outside the session (`RunCalloutBests`) also count when beaten; the apps
    pass none, so "new top speed" stays a best of this session. All-time records have
    their own alert on the watch (see "New record alert").
  - **Runs ending together.** A stop that confirms a turn also ends the run after it, so
    two runs can end on one fix. They get one haptic (the new-best one if either set a
    best) and one sentence naming both, so the latest is never dropped: "Runs 6 and 7,
    fastest 25.1 knots. New ten second best, 23.4.", with the faster top, the 10 s best
    as of the latest run's end, and the record words for any best either run set.
  - The haptic plays at every callout, like a lap's. The sentence follows the spoken
    cue rules above: it is dropped within 10 s of another cue, and while a countdown,
    man-overboard or anchor alarm owns the audio, or the watch speaker is under water
    lock without headphones. It speaks while auto-paused, as laps do.

- **On screen** (display only; nothing here changes what is spoken, when, or which haptic
  plays). On the device that records, so a haptic always has something to look at:
  - **Cue status.** While a recording has spoken cues on, a speaker sits in the live
    status line (iPhone: beside "Recording"; watch: in the metrics and strokes page
    headers). It shows struck through while cues cannot play, with the reason for
    VoiceOver ("Spoken cues muted, water lock"): water lock without headphones, a
    countdown, man overboard, the anchor alarm, or a spoken voyage log entry being
    captured (docs/voyage-log.md) (`CueSpeaker.muteReason`, checked each
    second). A target sign shows when paddling targets are set.
  - **Banners** appear for 5 s beside the iPhone recording status. On Watch they use
    the secondary readings on metrics pages, the middle of the map or the bottom of
    other pages. They never cover the controls page or the MOB button. They show a run
    callout ("Run 7 · 24.8 kn", "New best · Run 8 · 27.2 kn"), a paddling target cue
    ("Stroke rate high · 64 spm", "Speed on target"), a sailing layline ("Port layline ·
    0.23 nm") and, for a lap or timed cue held back by one of those blockers, "Cue muted:
    water lock". A distance alert, run callout or layline whose sentence was held back
    carries that note as a second line. On the watch a target banner is left out on a page
    already showing that metric's badge. On the watch a new personal record has its own
    ("New personal best · 500 m", see "New record alert").
    Within a second of one banner a less important one is dropped, not queued (personal
    record, distance alert, run, layline, target, muted note, most important first).
  - **Last run.** The speed bests show the last run called out: "Last run 7 · 24.8 kn".
  - **Safety first.** No banner shows, and none waits to show, while a man-overboard mark
    is active or the iPhone's anchor alarm is sounding; the countdown has its own screen.
    Banners take no taps or focus. VoiceOver announces a banner (never a new record's)
    only when nothing was spoken for it, at low priority, so it queues behind VoiceOver's own speech, and only
    once it has shown for a second: one taken down by then (a mark, the anchor alarm, a
    more important banner) is not announced.
  - The iPhone mirroring a watch session shows none of these yet: the mirror carries no
    cue events.

## Paddling targets

Kayak, canoe and SUP can each set two optional target ranges (both off by default): a
**stroke rate** range in strokes a minute (20 to 140) and a **speed** range picked in the
sport's speed unit and stored in m/s. Each range is one setting holding both bounds, so
when the two devices edit a range at once, sync keeps the newer edit's whole range, never
one bound from each. A bound between the picker's steps (after a unit change, or set on
the other device) is never rounded just by viewing it; it shows as "≈3.9 kn" among the
steps. VoiceOver reads it with as many decimals as it takes to differ from every step,
marked as the current value ("Current, 3.499 kn" for 1.8 m/s, beside the 3.5 kn step).
The pickers, "From" and "To",
compare in m/s and offer no value that would meet or pass the other bound, and a step
that reads the same as the current value is left out. They are cues,
not session data: nothing is recorded. While recording, each target's live value is judged against its range
(`TargetRangeMonitor` in WaterKit):

- **Values:** the live stroke rate (above, "Strokes") and the live Doppler speed, never a
  speed from positions. A missing value (the rate blanks when paddling stops; a stale
  speed) has no state.
- **Settle:** a value is judged only after it has been present for 10 s in a row, counted
  again from each gap and each resume, so the rate's first cycles and the speed's
  pick-up after a stop are never judged.
- **Paused:** no state and no cue while auto-paused or paused, and any pause, however
  short, restarts the settle time: a Pause or Resume press (as pressed, even while it
  waits behind a GPS fix), a pause the engine reports (a pause and resume within one
  second), or an auto-pause dated back. The start countdown comes before recording, so it is
  never judged.
- **Hold:** a new state (low, in range, high) must be seen on every once-a-second update
  for 5 s before it counts; a reading back in the current state cancels it.
- **Hysteresis:** leaving needs only to cross a bound (the bounds count as in range);
  coming back needs to clear the bound by 1 spm, or 0.05 m/s for speed, capped at a
  quarter of the range's width.
- **Cues:** a confirmed drop below the range and a confirmed rise above it play
  different haptics, and a confirmed return a soft one. The first state of a session
  cues only when it is out of range. The last state is remembered across gaps and
  pauses, so coming back in the same state is silent. When both targets change at once,
  one haptic plays, a departure before a return.
- **Settings:** both targets are under the sport's *Alerts and cues*. On the watch, a
  bound's list opens at its current value.
- **Display:** the stroke rate and speed show "Low", "On target" or "High" with an arrow
  on the watch and the iPhone (and on the iPhone's mirror of a watch session), and
  VoiceOver reads it with the value.

## Back to launch

A safety aid for every sport, most of all kayak and SUP. **Not for navigation:** the
distance and bearing are a straight line from where the session started, which can cross
land, shallows or traffic. `ReturnToLaunch` in WaterKit is the reference. The turnaround
alert has its own, more cautious estimate (see "Turnaround alert").

**Design principle: doubt about the time home makes it longer, never shorter.** No
Doppler threshold can tell stop-and-go slow paddling from a stationary receiver's noise or
bias, so the rules below do not try to: where they cannot tell, they assume the slower case.

**Launch point.** The first fix the session engine accepts (see "GPS cleaning": a known
horizontal accuracy of 25 m or better, a valid position, at or after the start). It never
moves for the rest of the session. It is shown live only, not stored in the recording.

**Distance and bearing** from each accepted fix: great-circle distance and initial
bearing (degrees true), as for man overboard, and correct across the antimeridian. Within
50 m of launch the boat is **at launch**: no bearing (it would be GPS noise) and a time
home of 0. The arrow turns with the course over ground when the fix's Doppler speed is at
least 0.5 m/s and its course accuracy is 30° or better (or not reported); otherwise it
points from true north. A reading is shown for 10 s after its fix, then blanked until the
next one.

**Freshness on a mirroring iPhone fails stale.** There the 10 s also includes the
snapshot's age. The fix's age is measured by the watch when it sends the snapshot, on the
session's own clock, not when its screen last updated. The snapshot's age is its transit
time plus the time since the phone accepted it:
- **transit:** the phone's wall clock when it accepted the snapshot less the watch's send
  time, with the two clocks taken as they are, and 0 if negative (a watch clock ahead);
- **since acceptance:** measured on the phone's monotonic clock, which keeps counting while
  the phone sleeps and ignores changes to its wall clock. The time is stamped when the
  packet arrives, not when the card first shows it, so a card opened later still ages a
  snapshot from its arrival.

Both are taken once, when the packet arrives: the wall clock is never read again for that
snapshot, so setting the phone's clock back or forward afterwards cannot move its age.
There is no estimate of the offset between the clocks. A late packet, or a watch clock
behind the phone's, makes the card stale sooner, never later: a session's first packet 30 s
late is stale at once. A watch clock behind by more than 10 s keeps the card stale. A watch
clock ahead of the phone's hides lateness up to the difference, but the time since
acceptance still ages every snapshot. The card re-checks every second without waiting for
a new snapshot, so when snapshots stop it says "Position not current" instead of keeping an
old bearing and time home.

**Time home** is distance ÷ return speed. Speeds are trusted Doppler readings only (see
"GPS cleaning"), never position differences. Each accepted fix stands for the step from
the one before it. The step counts as **travel** when all of these hold:
- it is continuous, as the engine counts it: at most 5 s long, or longer but a GPS gap the
  engine bridged (see "Distance": under way at both ends and moved all the way). A boat
  whose receiver reports a fix every 6 s while under way still counts as traveling. One
  below the under-way speed at that cadence does not, and gets the conservative estimate
  below, which still updates with each fix;
- the engine is moving after it (not paused by hand, auto-pause or a vehicle leg);
- its own Doppler reading is trusted and at least 0.2 m/s;
- the time-weighted mean of the trusted Doppler readings over the trailing 20 s is at least
  0.25 m/s. The mean includes this step, counts only the part of each step inside the 20 s,
  and is cleared at a step that is not continuous.

It counts only for as much of the step as the engine added to moving time, so a step across
a manual pause and resume, or one the engine left in an auto-pause, counts for nothing.

The trailing mean keeps the jitter of a boat at rest from wearing down an established speed.
At rest the Doppler reads 0.1–0.3 m/s fix to fix, which averages to about 0.15 m/s over
20 one-second readings (for example, alternating 0.10 and 0.21, or spread evenly over
0–0.3). That is well under 0.25, while steady paddling at 0.3 m/s stays at 0.3. 20 s is
long enough to average the jitter out, and short enough that the end of a stop credits at
most a few seconds of slow readings. The per-fix 0.2 m/s floor keeps a reading at rest from
ever counting as zero-speed travel. A receiver with a steady bias at rest above 0.25 m/s
does count as travel. That is the safe direction: it lowers the mean speed and lengthens
the time home. Travel that the test misses, such as stop-and-go paddling, falls to the
conservative estimate below.

The return speed is, in order:

1. **Return travel:** the speed made good toward launch, `speed × cos(course − bearing to
   launch)`, averaged by time over the most recent 10 minutes of return-direction travel:
   fixes with a usable course (as for the arrow) within 45° of the bearing to launch, more
   than 50 m from it. A headwind or a foul current on the way back slows it, and so lengthens
   the time home. Used once there is at least 60 s of it; it keeps the latest return travel
   even after the boat heads out again.
2. **Outbound:** before that, once at least 60 s of travel is counted, 0.8 × the mean
   Doppler speed over all travel counted so far. The factor is a conservative guess: the
   way back may be into the wind or current.
3. **Conservative:** with less travel counted, away from launch, 0.2 m/s (a slow paddle),
   or the outbound speed of the travel so far when that is slower. So a boat away from
   launch always has a time home, and a few seconds of travel can only make it longer. A
   12 s push-off at 0.30 m/s followed by stop-and-go paddling that the travel test rejects
   gets 0.2 m/s, not 0.24 m/s from the push-off alone. The screens mark it as rough ("Home
   in ~5 min" with a "Rough" tag, "Assumes a slow pace"; see "Display" below).

A measured speed below 0.2 m/s is kept as it is. Raising it to 0.2 would shorten the time
home. A boat that has stopped keeps its time home from earlier travel, or the conservative
one. The time home is moving time at the return speed: it does not predict rests or stops
on the way back.

Limits: the straight line ignores the way around land; the outbound factor, the
conservative speed and the windows are not yet calibrated against measured trips. A boat
moving steadily slower than 0.2 m/s has every reading below the per-fix floor, so it gets
the conservative 0.2 m/s and a time home shorter than its own pace would give; the screens
mark it as rough.

**Display** (watch page and iPhone card; display only, the estimate is unchanged):
- **Bearing:** always "Launch · 270° true" (iPhone: "Bearing 270° true"). The number is
  always degrees true; only the arrow turns with the course, and a line says which way it
  is drawn: "Arrow relative to your course" or "Arrow points from north" (watch: "Arrow:
  your course" / "Arrow: north up").
- **At launch:** the house, the distance and "Near launch" once, with no time home or basis.
- **Basis line:** "From your speed toward launch" (return travel), "Estimate: 80% of your
  speed out" (outbound). The Watch also shows "Assumes a slow pace" for a conservative estimate.
  The iPhone uses the rough tag and speaks the assumption with the time.
- **Rough time home** (the conservative estimate only): "~" before the value, a "Rough"
  tag beside it, and "about … rough guess" in VoiceOver. It is **rounded up, never
  down**, so a guess does not look computed and doubt still only makes it longer: to the
  next 5 min under 1 h, the next 15 min under 10 h, and the next whole hour from there
  (33 h 3 min shows as "~34 h"). Other times home show as computed.
- **Stale or no fix:** "Position not current" (a mirrored reading too old to trust, with a
  warning icon and the reason) is distinct from "Waiting for a current position".
- **Always On (watch):** the arrow and bearing give way to "Raise wrist for direction",
  since a dimmed screen can be a minute old; distance and time home stay, and VoiceOver
  speaks no direction either.
- **VoiceOver direction:** a course-relative arrow is spoken relative to the course ("launch
  40 degrees left of your course", "behind you, relative to your course"), never in bow
  terms such as port or astern: the app knows the course over ground, not the heading, and
  a boat can point one way while drifting another. Man overboard uses the same words.

## Turnaround alert

An optional alarm built on back to launch: **"Turn back"** on a time budget. It is set per
sport (Settings → the sport → Turnaround alert: Off, 30 min to 4 h) and is **off by
default**. The budget counts from the start of the session in elapsed time, pauses
included: daylight and tide do not pause. **Not for navigation:** the time home is a
straight line at an assumed speed, and the screens say so. `TurnaroundAlert` in WaterKit is
the reference ([#273](https://github.com/esaueng/madegood/issues/273)).

**The guarantee: it fires by half the budget.** Once half the budget has passed since the
session started (15:00 on a 30 min budget), the alert is due: the rule of halves. That is a
function of session time and the budget alone. No GPS state, accuracy value, at-launch test
or estimate can hold it back or delay it; only a man-overboard mark holds it, and it fires
at the first check after (see "Repeats"). Without any fix it fires then too.

**The estimate can only make it earlier.** Before half the budget, it is also due when the
time out plus an estimated time home reaches the budget. The estimate never holds the alert
back: when it reads "at launch" or has no time home yet, it simply does not fire early.

The estimate is built to fail early, never late: any doubt should make it earlier. No
Doppler threshold can tell stop-and-go slow paddling from a stationary receiver's noise or
bias, so it has no thresholds at all. It uses a plain average in which rests count, so a
stop, a gap or a doubtful reading can only lower the assumed speed. That is **best effort**:
it rests on assumptions a receiver can break (below), and the property tests check it on
random outings, not for every outing. The backstop is what is guaranteed.

Every bound below assumes the boat never goes faster than a **top speed**. It is set per
sport (5 m/s for a kayak, canoe or SUP, 10 m/s sailing, 20 m/s windsurfing and 30 m/s
motorboating) and rises to 1.5 × the fastest trusted Doppler reading of the session when
that is faster (a kayak towed by a motorboat).

**The distance** is an upper bound on the distance to launch, taken as the session's first
fix. At each fix the bound is the fix's distance from the first fix plus both fixes'
accuracy radii, but no more than the bound at the fix before plus the time between at the
top speed, and never less than the fix's own distance (so a boat faster than the top speed
costs at most the accuracy radii). Between fixes it grows at the top speed: the boat may
have gone straight out. A first fix that comes late is still taken for launch; the backstop
covers a boat that left before it.

**The return speed** is 0.8 × the lower of two paces over the trailing 10 min (from the
session's first fix while it is shorter), **rests and time at launch included**:

`return speed = 0.8 × min(Doppler pace, displacement pace)`

- **The Doppler pace** is Σ (reading × credited time) ÷ the window's time. No position
  enters it.
  - Each step between accepted fixes is read at the **lower** of the trusted Doppler
    readings at its two ends: a speed that rose during the step counts at the old reading,
    one that fell at the new one. A step with an untrusted reading at either end reads 0.
  - That reading is **credited** for the step only when the step is no longer than 1.5 s
    (about one fix interval at 1 Hz) and no longer than 1.5 × the session's shortest step
    (steps under 0.5 s, timing jitter, aside), and never for time the engine counted as
    paused (a manual pause, an auto-pause or a vehicle leg; the engine's moving time says how
    much of the step was not paused). A Doppler reading is one moment: across a longer step
    the boat may have stopped in between unseen, so a longer step is credited nothing. Two
    steps joined by a lost fix are usually longer than that, so a lost fix usually credits
    no more than an untrusted one. Not always: two 0.75 s steps join into a credited 1.5 s
    step, and a record whose shortest steps were lost cannot tell.
  - Every other second still counts in the time, as stopped: rests, pauses, GPS gaps, every
    step of a slow fix cadence, and the time since the last fix.
- **The displacement pace** is how far the boat now surely is from the farthest point it
  occupied in the window, ÷ the same time. For each pair of fixes in the window, the later
  one's distance from the earlier, less both accuracy radii and the time since the later one
  at the top speed, bounds that distance from below. A straight line is never longer than
  the path, so on an accurate receiver this is never above the Doppler pace. It is what
  stops a receiver that reads a steady bias while the boat sits still from holding the
  estimate off: Doppler is still the speed, positions only cap it. It applies once 2 min
  have passed since the boat was last at launch (or the window began); over a shorter time
  the accuracy radii swamp the distance.

**Time with no fix.** More than 5 s after the last fix, the time home is also at least the
time since that fix ÷ 0.8, the time home of a straight run out at the pace it would come back
at.

**The time home** is the distance ÷ the return speed, and at least the time with no fix ÷
0.8. It is infinite when the return speed is 0. **The margin** is the budget − the elapsed
time − the time home. The estimate makes the alert due when the margin is 0 or less, away
from launch (the distance more than 50 m), but not in the first minute after the first fix:
a receiver's Doppler may not be usable yet, and a boat with no reading reads as one that
never moved. The alert is checked after every accepted fix and once a second, so it still
fires when fixes stop.

### Why the estimate fails early (best effort)

Each input the estimate lacks or doubts should only lower the return speed or raise the
distance, so it should only make the alert earlier. Property tests check each of these at
every second of random outings (free legs with rests, pauses and untrusted readings, or
straight stop-and-go ones, choppy for some seeds) and random fix cadences with gaps. They
pass on the tested seeds; review has found cases outside them, listed under "What is left
out", where the backstop is what holds.

1. **Position noise within the reported accuracy** (`positionNoiseNeverMakesItLater`).
   Compared with exact positions reported with no accuracy radius: the Doppler pace has no
   positions in it; each pair's distance less both radii is no more than the exact pair's;
   the distance bound is no smaller; and the boat counts as at launch no later. Errors of
   1–15 m, independent or drifting.
2. **Dropping fixes** but the first (`droppingAnyFixesNeverMakesItLater`,
   `thinningTheFixesNeverMakesItLater`, `atTwoHertzLosingFixesNeverMakesItLater`,
   `lostFixesStillAlert`). Fewer fixes leave fewer pairs, a distance bound no smaller (it
   grows at the top speed between fixes), an earlier last time at launch, and usually no
   more credited time. Each fix dropped with a chance of 5–90 %, or every fix after a
   random time lost, with noisy positions, at 1 Hz and at 2 Hz. A receiver that stops
   reporting as the boat leaves launch keeps the distance already covered.
3. **Doppler bias within the factor** (`dopplerBiasWithinTheFactorNeverMakesItLater`).
   Readings up to 1 ÷ 0.8 of the true speed (25 % high) alert no later than true readings
   with no margin (factor 1): 0.8 × the biased Doppler pace is at most the true one, and the
   displacement pace is the same.
4. **Losing speed information** (`losingInformationOnlyMakesItEarlier`). For the same fixes,
   readings lowered, made untrusted or paused only lower the Doppler pace.
5. **Rests, jitter and bias at rest** (`restsNoiseAndBiasOnlyMakeItEarlierThanTheMovingPace`).
   The **moving pace** is 0.8 × the mean speed under way, rests left out; the expected
   times in #273 come from it. At every fix where it is due, this is due, whatever a still
   receiver reads, including a steady bias faster than the paddling itself: the
   displacement pace counts a rest as time with no progress.

What is guaranteed is tested separately: the first alert never comes after half the budget
(`theFirstAlertNeverComesAfterHalfTheBudget`: noise up to three times the reported accuracy,
fixes dropped, the first fix up to the budget late, or no GPS at all), and the estimate only
ever adds due seconds to the backstop alone (`theEstimateCanOnlyBringItForward`).

Rests counting is what makes the estimate early. A paddler who stops 190 m out on a 30 min
budget is told to turn back after under 8 minutes of rest (at 10:50). The moving pace would
wait until 26:00. A repeat makes that cheap: it can be snoozed, and "Heading back" ends it.

### What is left out

The estimate breaks the rule above in these cases, each for a stated reason. None can delay
the backstop.
- **The first minute after the first fix.** A receiver whose Doppler is not usable yet
  would otherwise read as a boat that has not moved. A motorboat at 10 m/s with no usable
  Doppler for 40 s alerts at 13:19 on a 30 min budget, not seconds after leaving launch.
- **The displacement pace waits 2 min after leaving launch.** Until then only the Doppler
  pace counts. Ten minutes rigging at launch, then paddling at 0.4 m/s on a 30 min budget:
  the estimate alone would wait until 15:25, so the backstop fires at 15:00.
- **A late first fix is taken for launch.** A receiver with no fix until the boat is out
  reads the boat as at launch; the estimate does not fire early, and the backstop fires on
  time. (Counting the time before the first fix at the top speed, as an earlier draft did,
  made a still paddler with a cold receiver get "Turn back" at 1:30 or 2:00.)
- **A boat faster than the top speed** before any reading shows it (the top speed rises
  with the readings) can make the distance bound low by up to both accuracy radii, and the
  time with no fix assumes no more than the top speed.
- **An optimistic accuracy radius.** The bounds trust the receiver's reported accuracy. A
  receiver that reports 5 m while its positions drift ±15 m can make the displacement pace
  too high (in a case found in review, 13:40 instead of 12:13), or read a paddler 65 m out
  as 45 m, at launch, so the estimate never fires (the backstop does, at 15:00). There is
  no floor on the radius: it would break property 1.
- **Receivers faster than 2 Hz**, and records that lost their shortest steps: the crediting
  rule cannot tell a lost fix from the cadence (in a case found in review, the alert moved
  from 7:44 to 10:14).
- **A speed that changed more than once inside a 1.5 s step** is read at the lower of the
  two ends.
- **The distance is a straight line**, which can cross land, and **the pace out may not be
  the pace back** (wind, current, tiredness). These are limits of any estimate that only
  sees the way out.

### Repeats and "Heading back"

- The alert says "Turn back" (spoken as a safety cue), plays a safety haptic and shows a
  banner with a large **Heading back** button and a **Later** button. When the Watch
  automatically switches to Launch, **Heading back** stays dimmed for 1.5 s so a tap
  intended for the previous page cannot silence later reminders. **Later** works at once.
- **Once it has fired it stays due.** After any alert, from the estimate or the backstop,
  it repeats every 2 min until **Heading back**, whatever the estimate or the GPS does
  afterward: a better accuracy that puts the boat at launch, a slow return or drift does
  not cancel a repeat, and nothing infers that the boat is heading home
  (`onceFiredItRepeatsUntilHeadingBack`).
- **Later** snoozes it for 2 min on the recording device. Tapping the title does nothing.
  The alert then repeats as above. After a dismissal it fires again by every second, from the end of the snooze, at
  which a continuous 1 Hz record of the same outing is due, whatever fixes were lost
  (`aSnoozeNeverHidesAnAlertTheRecordSupports`).
- **Heading back**, on the watch or on a mirroring iPhone, ends the alert for the rest of
  the session: no more repeats, and the estimate does not re-arm it. It plays a safety
  haptic to confirm. On the iPhone it is sent to the watch over the mirrored workout
  session. Nothing is queued: the phone stores the sessions it was tapped for, and every
  snapshot of such a session that says the watch has not taken it sends it again, also
  after the phone relaunches. The phone shows no more banners for that session either way.
- Before any alert and before half the budget, back at launch the estimate does not fire.
- While a man-overboard mark is active, or a man-overboard press is under way, the alert
  (first or repeat) waits without using up a repeat, and the banner never covers the
  man-overboard page or button. It fires at the first check after.
- Like the other live banners, it never shows over the watch's controls page.
- The spoken cue respects the countdown and the anchor alarm. A routine cue never cuts it
  off (see "Spoken cues").

On a mirroring iPhone, each alert the watch fires is shown once (banner and haptic). It is
not shown again after the phone reconnects or relaunches. While a man-overboard mark or the
anchor alarm holds the screen, nothing plays and nothing is used up. An alert shows only
while the readings say it is due (from a watch app before this rule, one passed over can
read not due), and the phone acts on a change in that alone. Nothing shows for a session
the user said "Heading back" for, on the phone or, as the snapshot says, on the watch: a
phone that reconnects after the watch's Heading back shows no banner and plays nothing. A
banner already up on the phone closes as soon as a snapshot for its session says Heading
back or no longer due, instead of staying for the rest of its 30 s.

### Calibration (provisional)

The estimate's constants are set toward earlier from the synthetic scenarios in
`TurnaroundAlertTests`, not yet from measured trips. The backstop (half the budget) is the
owner's decision, not a calibration:

| Constant | Value |
|---|---|
| Backstop | half the budget |
| Window | 10 min |
| Factor | 0.8 |
| Longest credited step | 1.5 s, and 1.5 × the session's shortest step (from 0.5 s) |
| Top speed (kayak, canoe, SUP / sailing / windsurfing / motorboating) | 5 / 10 / 20 / 30 m/s, or 1.5 × the fastest reading |
| Displacement pace from leaving launch | 2 min |
| Time with no fix before it counts | 5 s |
| No estimate after the first fix | 60 s |
| Repeat | 2 min |
| Snooze after a tap | 2 min |

**Calibrate on real recordings** (#106, #107) in
[#289](https://github.com/esaueng/madegood/issues/289). Never move a constant toward later
without a measured reason, and keep the property tests and the twelve scenarios passing.

## Windward mark and laylines

Sailing only. The sailor pings a windward mark on the watch, and the watch shows the
distance, bearing, time and VMG to it, and the laylines. `WindwardMarkTracker` in WaterKit
(`Stats/WindwardMark.swift`) is the reference. **Not for navigation:** the GPS is on the
wrist, a few meters from the bow, and the laylines are an estimate from the boat's own
track (see "Limits").

**Pinging.** "Ping mark" on the watch's Mark page, pressed while passing the mark,
averages the fixes from 3 s before to 2 s after the press exactly as a start line end
does (see "Start line": accuracy ≤ 15 m, at least two fixes, each moved to the press
time along its Doppler speed and course, weighted by 1/accuracy²; `PositionPingAverager`).
Too few fixes: the ping fails with a failure buzz, the screen says "No GPS fix for the
mark. Ping again." and any earlier mark stays. Pinging again with a mark set asks "Move
the mark here?", and Clear Mark asks "Clear the mark?"; both confirmations follow the
watch's wet-hands rules. A mark lasts for the session and is recorded in it (`markPing`
events, docs/formats.md). Session detail does not draw it yet.

**The wind.** After a good ping the watch asks "Wind from": 16 compass points (N, NNE, …,
22.5° apart) on the Digital Crown, which works with wet hands and under Water Lock, or the
big arrows either side. It opens on the end of the current estimate's axis nearer the
user's last choice (on the last choice itself without an estimate); with no earlier choice,
or once the hold on the wind has ended (below), nothing is preselected, so the user must pick. Skip
("Clear" when a wind is set, spoken as "Clear Wind") leaves no wind, after a new ping too: the mark's distance,
bearing, time and VMG need no wind, only the laylines and their cue do. The wind button on
the Mark page ("Wind NE", or "Set Wind") asks again any time. The question takes the Mark
page's place rather than covering the session, so a swipe still reaches the controls' MOB
button; man overboard by any path closes it, and a ping that finishes during man overboard
asks nothing. The crown's detents play no haptic of their own (every haptic goes through
the priority gate). The setting is live session state only: it is not recorded, and a new
ping or clearing the mark keeps it.

**Distance and bearing** from each accepted fix: great-circle distance and initial
bearing (degrees true) from the fix to the mark, correct across 0/360° and the
antimeridian, with the same `Geo` helpers as back to launch. Within 30 m the boat is **at
the mark**: no bearing, arrow, time or layline. The arrow turns with the course over
ground when the fix's Doppler speed is at least 0.5 m/s and its course accuracy is 30°
or better (or not reported); otherwise it points from true north. A reading is shown for
10 s after its fix, then blanked until the next one.

**VMG to the mark** (velocity made good on course, VMC) = Doppler speed × cos(course −
bearing to the mark): positive closing on the mark, negative opening. It is the
time-weighted mean over the trailing 10 s, each fix standing for the step since the one
before. Only trusted Doppler readings count (see "GPS cleaning"); a trusted speed too slow
for a usable course counts as 0, a fix with no trusted speed adds nothing, and a gap of
more than 5 s between fixes clears the window. It is shown in the sport's speed unit.

**Time to the mark** = distance ÷ VMC, shown only while VMC is at least 0.3 m/s and the
time is at most 4 h. It is a straight-line time at the current VMC: on a beat the boat
has to tack, so it is the time if the current progress toward the mark holds, not a
prediction of the legs to sail.

**The laylines' wind.** The laylines use the user's wind, and only that, for their
geometry: every layline, tack side and inside/outside decision. The live wind estimate (see
"Sailing wind and VMG") knows only its axis, as GPS courses cannot tell a beat from a run
(a run gybing at 135°/225° in a 000° wind gives a confident estimate of 180°, its legs
taken as upwind), and it lags a shift, so it never places the laylines. It only gates them
(below) and can end the hold on the user's wind early. They are shown only while:
- the user has set the wind;
- there is a live estimate, it is not light air, and it is confident (the gates below);
- the user's wind still holds (below).

**Holding the wind.** Laylines last a fixed **5 minutes** after the user sets the wind,
and nothing extends them. The app's own wind check can only hide them early.
- **Set** (or Clear Wind) reads the continuous clock first thing at the tap, and the hold
  runs until 300 s after that reading. The deadline is never moved later, for any reason.
- **The wind check.** A steady leg fits any wind: only a tack or gybe measures it. Each
  one the session finds (see "Sailing maneuvers") gives the axis its course passed through
  (`LiveSailing.windMeasurements`: when, and the axis), found up to a refresh after the leg
  that follows it. One scan can find several, so the session passes on every one found in
  the last 120 s, in time order, and the tracker weighs each. Any measurement **30°** or more
  off the setting's axis ends the hold at once, a rounding (often 70° or more off)
  included, whatever else the same scan or a later one finds. Agreeing measurements change
  nothing. Every scan passes on its reading of every turn, and each is judged by its status:
  a disagreeing one ends the hold unless it is a turn that was already in the session's
  list when the user tapped Set and disagreed then too (a rounding just before the tap,
  found again by the next scan). A revised reading counts as found by the scan that revised
  it, so it stays in the list for the 120 s after that scan, however long ago the turn was
  first found (after a GPS gap of two minutes the first scan can revise a turn and would
  otherwise drop it the same moment). So a turn that agreed at the tap and is revised past 30° by
  the fixes after it (a short leg after it turns out to be part of it), by however little,
  ends the hold, and so does anything found after the tap, however its turn is dated (a
  turn made just before the tap but found after it can only hide the laylines). The
  session's turns, their count and the estimate keep each turn's first reading. Two readings
  are the same turn only if their spans overlap by more than an instant and start within
  0.5 s of each other; turns that merely touch, or any doubt, are different turns, and a
  different turn is judged afresh, which can only hide the laylines.
- **The clock.** Session time stops while the device sleeps (it runs on the boot uptime,
  as the recording's times do), so the hold runs on a clock that does not stop
  (`ContinuousClock`), and on that clock alone. The end is the moment it reaches the
  deadline, checked live: the readings the watch shows, a layline banner (which also goes
  then on its own), and a refresh the recorder schedules for that instant. The watch's Mark
  page checks the deadline itself as it draws, so readings cached before it are never drawn
  after it (on waking, say, before the refresh runs). A layline banner never leaves with an
  animation, whatever takes it down, so no exit transition begun just before the deadline
  draws it past. The banner overlay too decides as it draws whether a layline banner may
  show: only before its deadline, with the hold not ended and the readings still on that
  layline. The same test, by the clock at that moment, runs when the cue's banner is
  offered and just before the app posts it to VoiceOver (spoken cues off), whatever runs
  first after a watch wakes. The app never posts a layline announcement after the hold has
  ended, or within 5 s of its deadline. VoiceOver queues an announcement behind what it is
  already saying and the app cannot take it back, so one already queued may still finish
  after the deadline or a shift.
  The haptic and the spoken cue play at once with the cue, which the tracker raises only
  after checking the clock. Past the
  deadline the page shows "Laylines last 5 min" in place of a cached estimate gate as well. Any sleep,
  however short, counts. A fix's own time, or a time read before a stall, never moves the
  deadline, so a fix processed late, a backward step of the wall clock or a stalled read
  cannot keep the laylines up past it.

Once the hold ends the laylines stay hidden until the user sets the wind again, with an
honest reason: "Wind has shifted. Set wind again." when a turn disagreed, "Laylines last 5
min. Set wind again." when the time ran out. That reason comes before the estimate's gates
(no estimate, light air, low confidence, the mark downwind); only "At the mark" and "Set
the wind" come first. Nothing processed later revives them, an
agreeing tack included. Setting the wind (Set, or Clear Wind) redoes the latest reading at
once, so a cleared wind's layline never lingers. The check runs on every fix, at the mark
and without one.

So a wind shown is the user's, at most 5 minutes old, with no tack or gybe since the tap
measuring it 30° or more off. Between turns nothing is measured, and a tack in a reversed
wind agrees with the setting's axis, so within the 5 minutes the laylines assume the wind
has not moved far unseen.

**Tacking angle.** The estimate's leg angle (the angle between its two legs) once the
session has at least two tacks or gybes and the legs' bisector is within 45° of the wind
(so the legs are the beat's, not a downwind pair). Otherwise 100°, a conservative guess:
too wide a tacking angle overstands the mark, too narrow would fall short of it. The
screens say which: "Tacks 92°, yours" or "Tacks 100°, assumed".

**Laylines.** They run downwind from the mark at half the tacking angle either side of the
wind W. With the bearing to the mark B and off = B − W (signed, −180…180, positive
clockwise):
- |off| < half: **inside the laylines**, "Tack to reach the mark";
- off ≥ half: on the **port layline**, the mark lies on the port-tack course;
- off ≤ −half: on the **starboard layline**;
- |off| − half is how far past the layline the boat is; from 5° it is "Past the port
  layline", "Overstood by 7°";
- |off| > 90°: no layline (the mark is downwind).

**Gates.** No layline is shown, rather than a confident-looking wrong one, and the screen
says why ("No layline" and the reason):

| Gate | Condition | Reason shown |
|---|---|---|
| Wind not set | the user has not set the wind | "Set the wind to show laylines." |
| No wind | no live wind estimate yet | "Laylines need a few tacks." |
| Wind shifted | a turn measured the wind 30° or more off the user's (above) | "Wind has shifted. Set wind again." |
| Wind expired | 5 minutes since the user set the wind (above) | "Laylines last 5 min. Set wind again." |
| Light air | the estimate is a light-air one | "Light air: the wind estimate is too rough." |
| Low confidence | axis confidence < 0.6, or axis uncertainty > 15° | "The wind estimate is not sure enough yet." |
| Downwind | the mark more than 90° off the wind | "The mark is downwind of you." |
| At the mark | within 30 m | "At the mark" (the title, with no reason) |

The wind button sits right under the reason, one tap from setting it.

**Layline cue.** Reaching a layline from inside plays a haptic (watch: the navigation
"maneuver" haptic) and shows its banner (see "On screen": "Port layline · 0.23 nm"). The
banner stays only while the readings still show that layline with the same wind: it goes
at the next second's refresh once the hold ends, at once when the wind is cleared or set
to another direction, the boat leaves the layline or the readings go stale. With
any spoken cue on for the sport it also says "Port layline, mark …" with the distance in
the sport's units (`SpokenCue.layline`). To keep a boat
tacking near a layline from setting it off again and again:
- a layline cues only once it is **armed**: the boat has been seen inside it by at least
  max(5°, atan(15 m ÷ distance)), so near the mark the margin is about 15 m across;
- no cue within 30 s of the last one;
- a crossing caused by the user setting the wind re-bases silently, as does a layline
  first seen from outside (a new mark, the first wind estimate, a gate lifted). Any gate
  disarms both laylines.
- a GPS discontinuity (a new anchor: the first fix, more than 30 s without one, or
  recovering from rejected fixes; or a gap longer than 5 s) disarms both laylines too, so
  the first fix back never sounds a crossing nobody saw.

The cue is routine. Its speech goes through the spoken-cue gate (see "Start countdown
and distance alerts"): it is dropped within 10 s of another cue and never interrupts or
delays a safety cue. Its haptic and a ping's result buzz (success or failure) are routine haptics (see
"Haptic priority"): dropped while a man-overboard press runs or its mark is active, and
just after the man-overboard haptic, so a ping finishing after a MOB press never buzzes
over the MOB confirmation; the Mark page still shows the result. They, the banner and the
speech are also held back while an anchor alarm is due or sounding or a start countdown
runs.

**Display** (watch Mark page and iPhone card; display only):
- **Bearing:** always "Mark · 045° true" (iPhone: "Bearing 45° true"); only the arrow
  turns with the course, with "Arrow: your course" / "Arrow: north up" beside it, as back
  to launch.
- **Values:** distance, "To mark" (time) and "VMG" (iPhone: "VMG to mark"), a "−" when
  opening. A phone older than the watch that gets a layline state it does not know shows
  "No layline" and "This watch app is newer than this phone app."
- **Always On (watch):** the arrow and bearing give way to "Raise wrist for direction";
  distance, time and VMG stay, and VoiceOver speaks no direction either.
- **VoiceOver:** the distance carries the direction relative to the course ("mark 40
  degrees right of your course"), never bow terms, as back to launch; the layline (watch)
  reads as one sentence with its reason or the tacking angle.
- **iPhone:** while mirroring a watch session the card shows the watch's distance,
  bearing, time and VMG to the mark, with the same freshness rule as back to launch (fix
  age plus snapshot age within 10 s, else "Position not current"), and "Laylines on
  watch" in place of the laylines. A snapshot's age on the iPhone rests on both devices'
  clocks, so it cannot tell when the watch's hold on the wind ends: the watch mirrors no
  laylines, and the card drops any an older watch app sends. The phone does not ping
  marks for its own recordings.

**Limits.**
- **No current or leeway.** Everything uses the course over ground. In a current the
  laylines move: a foul tide needs more than the layline shows, a fair one less. Leeway
  is in the measured tacking angle only once it has been measured.
- **GPS course, not heading through the water.** The tacking angle is the angle between
  the courses over ground on the two tacks, assumed symmetric about the wind.
- **The user's wind must be right.** The laylines are drawn from it, so its error is
  theirs. The picker's 16 points are 22.5° apart, so rounding alone can put them 11.25°
  off; a tack agreeing within 30° leaves a setting up to 30° off (plus the tack's own
  error) shown for the rest of the 5 minutes.
- **A shift within the hold goes unseen until a turn measures it.** The laylines stay on
  the user's wind for up to 5 minutes after Set, whatever the wind does meanwhile on a
  straight leg. A wind veering 0.5°/s is 30° off within a minute; any tack or gybe 30° or
  more off ends the hold, so a shift is caught at the next maneuver or by the clock.
- **What the hold costs.** No recorded race is in the fixtures yet, so it is measured on
  synthetic ones (`howOftenARaceAsksForTheWindAgain`): a 1 h windward-leeward race (three
  laps and a last beat, 10 s roundings) in a steady wind (±8° oscillations, a 10° veer,
  tacks and gybes every 60 to 150 s), with tacks every 1 to 3 minutes, with a 4 minute
  luff before the start, and in a shifty wind (±15° every 5 minutes, a 30° veer, ±6° of
  course noise), alone and with tacks every 1 to 3 minutes. The user sets the wind to the
  picker's nearest point as soon as the estimate is confident and again, at most once a
  minute, whenever it is hidden. Times the race asks for the wind again an hour, by fixed
  hold (nothing extends it):

  | Hold | Steady | Tacks 1–3 min | Luff | Shifty | Shifty, tacks 1–3 min |
  |---|---|---|---|---|---|
  | 3 min | 21.7 | 19.7 | 21.8 | 20.7 | 10.3 |
  | **5 min** | **13.5** | **13.5** | **14.2** | **14.5** | **7.2** |
  | 10 min | 6.2 | 6.2 | 7.6 | 7.2 | 5.2 |

  Four to seven of them are turns 30° or more off the setting, almost all of them the
  roundings, each of which ends the hold (in the luff race one is a rounding found again by
  a rescan that moved its start by a second, which counts as a different turn); the rest are the hold running out (3 minutes: 6 to 16 an
  hour; 5 minutes: 3 to 8; 10 minutes: at most one, as every leg here is shorter than 10
  minutes and a rounding ends the hold first). The laylines are shown for nearly all the
  upwind time the estimate is confident: at 5 and 10 minutes 91% steady, 84% with tacks
  every 1 to 3 minutes, 92% with the luff and 85 to 86% shifty (at 3 minutes 82 to 88%);
  in the shifty race with tacks every 1 to 3 minutes the estimate itself is rarely
  confident (19%). In the steady races the shown wind is never more than 30° off; in the
  shifty ones it is for 25 s and 97 s an hour at 5 and 10 minutes (at most 38°), and 138 s
  and 113 s at 3 minutes, where the user sets the wind more often. 5 minutes is the
  default: about one ask a leg or rounding, and an unseen shift bounded to 5 minutes.
  10 minutes asks half as often here only because no leg in these races outlasts it, so
  they cannot show its cost: a shift on a long leg would go unseen twice as long.
- **Not calibrated on the water yet.** The gates, the 100° default, the margins and the
  30 s interval come from synthetic tracks; no recorded race has checked them.

## Following a route

Voyages. The phone follows a planned route and shows the next waypoint, the cross-track
error, VMC and the times to go (docs/voyage-navigation.md). `RouteFollower` in WaterKit
(`Routes/RouteFollower.swift`) is the reference, fed every fix the engine accepts, in time
order. **Not for navigation:** a phone's GPS, a spherical Earth and the boat's own Doppler
readings; no tide, current, leeway, depth or hazard is known.

**Geometry.** Legs are great circles between waypoints, on a sphere of the mean Earth
radius (accurate to about 0.5 % against WGS 84, well inside GPS noise for these
distances). The math uses unit vectors, so legs across the antimeridian or near a pole
need no special case. The first leg runs from where the boat was at the first fix after
following starts (or after "restart leg") to the first waypoint; each later leg from the
waypoint before. Making a waypoint active by hand uses the leg from the waypoint before it.

- **Distance and bearing** to the active waypoint: great-circle distance and initial
  bearing, degrees true; no bearing within 1 m.
- **Cross-track error:** the distance off the leg's great circle, positive to the right of
  the leg (steer port), negative to the left (steer starboard). Within **1 m** of the leg
  there is no side. A leg shorter than 1 m (a waypoint repeated) has none.
- **VMC:** velocity made good on course to the active waypoint, the time-weighted mean of
  Doppler speed × cos(course − bearing) over the last **30 s**, as for the windward mark: a
  course counts only at **0.5 m/s** or more with a course accuracy of **30°** or better
  (none reported counts), a trusted speed under 0.5 m/s counts as 0, and a gap over **5 s**
  or a new GPS anchor clears the window. A new leg clears it too.
- **Time to go** to the waypoint is distance ÷ VMC, shown only while VMC is at least
  **0.3 m/s** and the time is under **7 days**. To the route's end it adds the legs after
  the active waypoint at the mean Doppler speed over the same window (the boat is assumed
  to sail them straight at its current speed); none when either part is unknown. ETAs are
  the fix time plus these.
- **Arrival:** inside the waypoint's arrival radius (default **100 m**, 10 m to 5 km), or on
  passing the line through the waypoint at right angles to the leg, having been before
  that line on this leg, each by more than **1 m** (a fix on the line is neither). A boat
  that misses the circle still moves on; one already past the line when the leg starts
  must reach the circle. The next waypoint then becomes
  active and the same fix is checked against it. Reaching the last one finishes the route.
- **Laylines** to the active waypoint use the wind the caller gives (where it is from and
  the tacking angle), with the same geometry as the windward mark's (`LaylineStatus.toward`).
  None without a wind, inside the arrival radius, or with the waypoint downwind.
- **Position age:** a reading more than **5 s** older than now is stale.

**Magnetic bearings.** Bearings are degrees true inside. For steering by compass the app
can show them magnetic, with the declination from the World Magnetic Model 2025
(`MagneticDeclination`, NOAA NCEI's public-domain WMM2025 coefficients, degree 12, valid
2025.0 to 2030.0). Magnetic = true − declination (east positive). It is computed for the
boat's position at sea level and the date in UTC, and matches every one of NOAA's 100
published WMM2025 test values (X, Y, Z within 0.001 nT; D to the file's 0.01°). There is
none outside the model's dates or at a geographic pole. Where the horizontal field is
under **2000 nT** (near the magnetic poles) the compass is unreliable and bearings stay
true; under **6000 nT** it is marked `caution` for the app to warn. The next model
(WMM2030) replaces it in a release before 2030; the table is NOAA's file unchanged,
checked by a test.

**Route alarms** (`RouteAlarms`, WaterKit `Routes/RouteAlarms.swift`). Fed every reading
and arrival, and ticked once a second between fixes:

- **Off course:** the cross-track error beyond the limit (default **100 m**, 10 m to 5 km)
  for **5 s** of fixes, so one noisy fix never alarms. Back on course under **80 %** of the
  limit. Judged only from a fresh reading with a leg; an arrival, a chosen waypoint or a
  restarted leg starts it again.
- **Arrival** at each waypoint, and at the route's end.
- **Lost GPS:** no fix for **10 s** (the readings show as stale from 5 s). The next fix is
  "GPS back"; off course is judged again from it, with its 5 s.
- Off course and lost GPS repeat every **60 s** while they last. A clock that goes back
  restarts that wait rather than alarming early. Each alarm can be turned off.
- Several from one update come most urgent first: lost GPS, off course, the route's end,
  a waypoint, GPS back, back on course.

**On the iPhone** (Voyages). "Follow Route" in a route's
menu follows it with the positions of the active voyage leg (`RouteNavigator`); ending the
leg stops it, and a relaunch during the leg follows on from the same waypoint. The
dashboard shows the chart (north-up or course-up), the next waypoint, bearing (true or
magnetic by setting, magnetic at the boat's position), distance, the cross-track error with
the side to steer, VMC and the ETAs to the waypoint and the route's end (the clock time and
time to go); stale readings are dimmed with the fix's age. A red-on-black night palette
covers the dashboard's chrome. Each update plays at most one alarm, the most urgent, so a
second haptic never cuts off the first: a routine haptic through the gate (below), and its
sentence through spoken cues if "Speak alarms" is on ("Off course, 150 meters right of the
leg. Steer port."). Nothing plays while the anchor alarm is due or sounding, and man
overboard drops them as it drops every routine haptic and cue; the banner still shows them.
The Live Activity shows the next waypoint, distance, bearing and ETA, and the alarm while it
lasts, at most every 5 s unless the waypoint, alarm or finish changes, and stale 15 s after
its fix.

**On the watch** (#381, Voyages). While the iPhone follows a route and the watch app is open
and reachable, the phone sends a glance over WatchConnectivity (`RouteGlance`,
`WatchRouteLink`): the next waypoint and its number, the bearing as the phone shows it (true
or magnetic), distance, cross-track error with the side to steer, the ETA to the waypoint,
the fix time, and the latest alarm. It goes at most every **2 s**, and at once when the
waypoint, an alarm, lost GPS, off course, the finish or staleness changes. Nothing is queued
while the watch is out of reach: the watch asks for the latest glance when its app becomes
active, when its connection to the phone is ready, and when the phone comes back in reach.
Each message carries its place in the phone's order (the phone app's run, when that run
started, and a count), and the watch drops one without it: a late reply never replaces a
newer glance or the end, even from a run of the phone app that has since ended. A run that
started earlier, as with a phone clock set back, is taken once the watch has taken nothing
for 5 minutes; a run replaced by another is not taken again (the watch app remembers the last 64 while it runs). Values beyond any display (a distance over 100 000 km, a time outside
1970–2286) make the watch drop the glance, and it shows no ETA 7 days or more ahead. The watch shows it as a card on the start screen and as a page after the sport's
pages during a session, with "Not for navigation", the alarm while it lasts, readings dimmed
when stale or without GPS, and the phone's age from **10 s** without news; it drops the
glance after **5 minutes** without news or when the phone stops following. Each new alarm
plays its haptic on the watch once (off course and lost GPS as a warning, an arrival or the
route's end as a success), through the watch's routine haptic gate, so man overboard and
the anchor alarm on the watch come first. An alarm older than **15 s** when it reaches the
watch plays none, an all-clear plays none, and one the phone held for its anchor alarm
never reaches the watch.

## Heart rate

Current heart rate is the latest reading. Average is the mean of the readings in moving
time, and max the highest of them, as time in zones counts only moving time: readings in
a manual pause, an auto-pause, a vehicle leg (see "Transport") or a portage are left out,
from where the pause or leg is dated back to, and a reading at a stop made while paused
is in the pause. A lunch break paused by hand no longer pulls
the average down (an hour at 140 bpm and 30 minutes at 75 bpm averaged 118 bpm). The
average is still per reading, not weighted by time. Readings that are not positive and
finite are ignored. Live, a reading counts until a pause dated back over it is confirmed,
as distance does.

**Heart-rate zones** apply to all sports. The default maximum of 190 bpm is a starting
point. Set your own maximum (60–250 bpm) and optionally change the four thresholds in
iPhone **Settings → Heart Rate Zones**. Maximum and thresholds sync independently with
Apple Watch. By default, zones 2–5 start at 60%, 70%, 80% and 90% of maximum, respectively.
Zone 1 covers all positive readings below 60%, and zone 5 includes readings above maximum.
Custom thresholds are increasing whole percentages. The watch shows the current zone
during recording while active and while the latest valid reading is at most 15 s old.

**Time in zones** is an estimate calculated when opening the iPhone session detail, using
the current settings. Each valid reading represents the interval until the next reading,
provided both readings are valid and at most 15 s apart. The interval ends early at a manual
or replayed auto-pause, and counting resumes with the first valid reading at or after
resume. There is no time credited before the first reading, after the last, through sensor
gaps, or across removed trim intervals. Sessions without a qualifying interval omit the
breakdown.

## Anchor alarm

The iPhone measures great-circle distance (m) and initial bearing (degrees true)
from the most recent position to the selected anchor point. Bearing is omitted at
the anchor itself. The swing radius is stored in meters and displayed in meters or
feet according to the motorboat distance setting. The circle is not for navigation.

Each usable fix is placed against the swing radius using its horizontal accuracy:

| Placement | Rule | Effect |
|---|---|---|
| Inside | distance + accuracy < radius | Clears the outside count and confirmed drift; renews the GPS backup |
| Edge, within | the accuracy circle crosses the radius, distance ≤ radius | Leaves the count unchanged; renews the GPS backup, unless a fix beyond the radius (edge or outside) came after the last inside fix |
| Edge, beyond | the accuracy circle crosses the radius, distance > radius, not confidently outside | Leaves the count unchanged; does not renew the GPS backup |
| Outside | distance − max(accuracy, 5 m) > radius | Counts toward drift; does not renew the GPS backup |

With good GPS (reported accuracy of 5 m or better), confident outside therefore needs
fixes more than 5 m beyond the selected swing radius. Drift is confirmed after three
distinct confidently outside fixes, each arriving no more than 60 s after the previous
confidently outside fix; a longer gap starts the count again from that fix, so three
fixes minutes apart do not confirm drift on stale evidence. A confidently inside fix
resets the count and clears the confirmed drift state. Fixes with unknown accuracy,
accuracy worse than 25 m, or locations older than 15 s do not enter the calculation.
These readings are live only and do not change the session summary or track format.

The swing gauge on the Anchor Alarm screen shows the alarm's own placement of the
current fix, never a classification of its own: red "outside" only when the alarm
counts the fix confidently outside, "possibly outside" for an edge fix beyond the
radius, near the edge for an edge fix within it or an inside fix whose accuracy reaches
80 % of the radius, and "dragging" while drift is confirmed, including during a snooze.

The iPhone schedules a GPS backup alarm for 120 s after arming. Only usable fixes
that place the boat inside the swing circle, or on its edge within the radius with no
fix beyond the radius since the last inside one, before drift is confirmed, can renew
it. So a boat whose fixes keep straddling the boundary (for example 50 m ±20 m from a
40 m circle, 43 m ±1 m, or 39 m and 44 m ±10 m in turn) gets the
GPS backup alarm within 150 s even though drift is never confirmed, and so does a boat
whose fixes are all worse than 25 m (in a cabin). The backup alarm says "Check anchor and
GPS", distinct from "Anchor dragging". After drift is confirmed, no fix renews the GPS
fallback deadline until a confidently inside fix clears drift. After the first eligible
fix, renewals are coalesced to one per 30 s of fix time. Each renewal sets a deadline
150 s after its fix, giving the latest eligible fix at least 120 s and up to 150 s before
the backup is due. The app installs the replacement before canceling the previous
scheduled alarm. Alarm changes and a once-per-minute foreground check restore missing
coverage. An alarm that disappears before it has been observed ringing is restored at
its original deadline, or as soon as AlarmKit can schedule it if overdue. Significant
clock changes and foreground checks reconcile both fixed system alarms against saved
monotonic deadlines.

Use Stop on the system alarm or in the Anchor Alarm screen. Stopping the current
GPS backup snoozes it for 120 s. The next eligible fix can renew it immediately.
Stopping an older GPS backup leaves the current deadline in place.
Stopping the drift alarm schedules another alert after 120 s of elapsed time if
drift is still confirmed. A confidently inside fix clears the scheduled drift
re-alert when it can still be safely canceled, and a new alert requires drift
to be confirmed again. Automatic cancellation requires more than 10 s until the
pending alarm is due, allowing for app preemption and AlarmKit processing time.
AlarmKit reads state and cancels in separate calls, with no atomic check-and-cancel.
The app estimates the time left three ways and the smallest counts: by the monotonic
clock since a reading taken before the alarm's state, by the monotonic clock since a
wall-clock reading just before the cancel, and by the wall clock again after it, so both
suspensions and clock corrections count. It does not cancel unless all three show more
than 10 s left, and if the cancel finished within a second of the alarm's due time or
later by any of them (iOS
suspended the app between the calls, or the wall clock was corrected forward, which
moves a fixed alarm), the alarm may have started ringing, so the app sounds it again at
once (the GPS backup due in 1 s, or the drift alarm) while the anchor watch is armed. Stop then works as above.

Known limits:

- Delivery with the iPhone locked, suspended or force-quit for hours, and the battery
  cost, are not yet verified on a physical device
  ([#112](https://github.com/esaueng/madegood/issues/112)). Re-sounding after a late
  cancel only happens when iOS runs the app again after the cancel. Repeated wall-clock
  corrections in both directions within seconds of a cancel could still defeat the
  estimates; no reading of the clocks can rule that out.
- The anchor point is the selected map point or a single fix; its own error is not
  known to the alarm. A center set from a fix 8 m off moves every distance by up to 8 m.
- Three confidently outside fixes can be correlated GPS error (multipath near a quay),
  and the 5 m margin and three-fix count are not yet calibrated against measured false
  alarms.

## Man overboard

A press marks the pin from the position measured nearest the press in time, from the
latest position this device has (a recording's accepted fixes or the MOB screens' own
location updates) and CoreLocation's cached fix, if it is at most 120 s old and its
reported accuracy, when known, is 50 m or better. Times compare on the monotonic clock.
With no such position, the press waits for the first fix, and after 15 s falls back to a
cached fix that recent and accurate.

The pin is exact when its fix was measured within 10 s of the press, either side, with
an accuracy of 25 m or better (or unknown, for a recording's filtered fixes; a cached
fix needs a known accuracy). Otherwise it is **approximate**: the screens, the Live
Activity and the watch say so, with how long before or after the press the fix was
measured, and an approximate pin from a cached fix never takes the guidance target from
a mark made from a real fix. For 30 s after the press, a later fix can replace an approximate pin only when it
was measured no more than 10 s after the press and nearer the press in time than the
current pin, whatever its accuracy (at 10 m/s, a 5 m fix from 8 s after the press is
farther from the person than a 30 m fix from 1 s before it): the pin moves toward the
moment of the press, never to where the boat went afterwards. When the watch moves a pin
the iPhone has taken from it, a later snapshot of the same recording moves the iPhone's
copy too, only if the move follows the same rule; an older watch app's move to a later
fix is ignored.

Guidance needs a fix at most 10 s old. Distance is great-circle and the bearing initial
true. The arrow turns with the course over ground only at 0.5 m/s or faster with a
course accuracy of 30° or better; otherwise it points from true north. A recording's
`mob` event stores the pin, its age at the press (`positionAge`), the signed offset of its
fix from the press (`positionOffset`, s), its accuracy (`hacc`, m) and whether it is
approximate. A press still waiting for a fix stores no position.

## Haptic priority

Every haptic goes through one gate (`HapticGate`), on the watch and the iPhone, because on
the watch a second haptic can cut off one still playing. Man overboard (a mark, a
press waiting for a fix, the refusal at the mark limit, a watch mark reaching the
iPhone), the anchor alarm (the iPhone's warning that its system alarm could not be set)
and the turnaround alert ("Turn back", and the confirmation of "Heading back") are
**safety** haptics; everything else is **routine**: the countdown, sync, recording start,
Pause and Resume (the watch's controls and Action + Side), laps, marks, distance alerts,
run callouts, the watch's new record alert, paddling targets, the start line's buzzes,
the windward mark's layline cue and ping result, and the iPhone's route alarms (off course
and lost GPS, arrivals). Nothing
plays a haptic around the gate (`HapticGateTests` scans the sources).

- A safety haptic always plays at once, even over a routine one.
- A routine haptic is dropped, never queued, while man overboard is active (a mark is
  set or a press waits for a fix, as for spoken cues), while a man-overboard press runs
  (it can release held fixes that pass a distance alert or end a run before its mark is
  set), and for **3 s** after any safety haptic (`HapticGate.guardWindow`): longer than
  the watch's notification and failure patterns (under 1 s), with room for the screen
  update after a press, which plays a distance alert's haptic, and short enough that a
  routine haptic after a cleared mark is not lost for long.

Banners and spoken cues are unaffected; spoken cues follow their own rules (above,
"Start countdown and distance alerts"). Every safety haptic is also announced
(`HapticGate.safetyHapticPlayed`), so the iPhone stops listening for a spoken voyage log
entry at once (docs/voyage-log.md).

## Personal records

The iPhone keeps each sport's personal records over History: the best value of each kind
and the session that set it (History → Personal records). They are personal bests from
the sessions on that iPhone, not certified records, and the page says so.

| Sport | Records |
|---|---|
| Kayak, canoe, SUP | Fastest 500 m, 1 km and 5 km (time, lower is better) |
| Windsurfing | 2 s, 10 s, 5 × 10 s, 100 m, 500 m, nautical mile, 1 hour, Alpha 500 (m/s) |
| Sailing | Mean upwind VMG (m/s) |
| Every sport | Longest session (moving time) and farthest session (distance) |

- **Values come from session detail.** Each record is the value session detail shows for
  that session, from the same replay of the selected track (a trim applies): moving
  time and distance as in "Moving time and auto-pause" and "Distance", windsurf
  categories as in "Windsurf speed categories", and upwind VMG as in "Sailing wind and
  VMG". Opening a record opens its session.
- **Paddling fastest distances.** The shortest time to cover 500 m, 1 km or 5 km in one
  stretch of the engine's accepted moving steps, the same steps as "Paddling replay
  splits": a pause, a stop, a step to a new GPS anchor or a step longer than 5 s ends a
  stretch. A span may start and end between fixes, interpolating time in proportion to
  distance along a step, so the best 1 km is never slower than any complete 1 km split.
  A vehicle leg's steps are rolled back with it. The engine finds them as it goes, so
  live and replay agree; they are not stored in the track summary, and older recordings
  get them when History analyzes them again.
- **Sailing upwind VMG** needs the wind's side. Only a wind direction the user entered
  gives it here (the estimate alone can't tell upwind from downwind, and a forecast
  comparison stays on the detail screen), so only those sessions have a VMG record.
- **Which sessions count.** Every analyzed session in History. Recently Deleted is left
  out: deleting the session that holds a record gives the next best, and restoring it
  gives the record back. A re-analysis (a trim, a new wind direction, an analyzer
  update) recomputes them. A recording History can't analyze yet doesn't count; the page
  says how many are waiting.
- **Ties.** A value must beat the record by more than one part in a billion. A tie keeps
  the session that set it first (the earlier start; at the same start, the lower session
  ID), so a record moves only when it is beaten.
- Invalid values (not finite, zero or negative) are never records.

### New record alert

The new record alert plays on the watch only. During a watch session, when a running best
beats a stored record, the watch plays a success haptic (a routine haptic, see "Haptic
priority") and shows a banner ("New personal best · 500 m"). It is never spoken. It is
distinct from the windsurfing run callouts' "New top speed", which is a best of this
session only. It is on by default per sport (Alerts and cues → New personal best).

An iPhone recording plays no live record alert of any kind: no haptic, banner or speech.
Its records are still computed and saved, and show in the session summary, the records
page and the stored records once History has analyzed it.

- **Which records.** Every kind of the sport except upwind VMG (a live session has no
  wind side). With the alert off, and always on the iPhone, the live engine does not
  track the paddling distance bests at all (session detail still shows them).
- **Settled values only.** The engine can still take back what it has counted: an
  auto-pause is dated back to where the boat slowed (up to 10 s, more while the stroke
  rhythm held it), a vehicle leg to the last slow fix up to 60 s before its 10 s hold, and
  a portage to where it began (75 s of history). So the longest and farthest session
  compare the moving time and distance as they stood before the earliest point any of
  those could still reach, and the paddling distance bests compare the fastest spans
  over the steps that ended by then, kept apart from the live bests: a faster span still
  settling never hides one that has (a paddler speeding up keeps setting a faster live
  500 m at every fix). Speed bests are windowed bests of the fixes and are compared at
  once. A paddling distance record is announced up to about 75 s after the span ended
  (the vehicle leg and portage windows), and a tow or portage rolled back in that time
  never sets one.
- **Once.** Each record is announced at most once a session, at the first fix or second
  where a settled value beats it; alerts are at least 30 s apart, and records settled in
  between are announced together at the next one. Nothing is announced after the session
  ends. The haptic and banner play under water lock.
- **Silent after any safety alert.** Once a safety event fires on the watch during a
  session, the watch announces no more record alerts for the rest of the session: no
  haptic or banner. The safety events are a man-overboard press (marked, waiting for a
  fix, or refused at the mark limit) and the turnaround alert's "Turn back" (spoken,
  haptic or banner). A record settled before the first safety event but not yet
  announced when it fires (waiting out the 30 s between alerts) is silenced too. Records
  are still computed and saved: the session's bests show in session detail, and it
  raises the records like any other session. The latch belongs to one recording: it is
  never cleared within the session, and the next recording starts clear. Each event
  latches the recording the moment it fires, so one that comes and goes between two
  fixes is not missed, and a record banner showing comes down then. The safety alert
  comes first: its haptic plays and "Turn back" is handed to the speaker before the latch
  sets. At every update (each fix, accepted or rejected by the filter, each heart rate or
  event, and each second) the recorder judges safety first (the turnaround check, then
  every safety event so far), then records, in one place, so a record and a safety alert
  on the same update never both play.
- **The cost.** After a man-overboard drill or a turnaround reminder there are no live
  record alerts on that outing. This is deliberate. Telling a record set before a safety
  alert from one set during it needs to know when each value improved in data time, and
  delayed fixes, rollbacks, fixes without Doppler speed and late turn confirmations kept
  placing that time wrong (review of #304). The latch needs no timing, and a record alert
  is the one thing worth losing.
- **The watch's own safety only.** The watch never hears about the iPhone's anchor
  alarm, which it could learn only late, if at all, over WatchConnectivity. So a record
  tap on the watch can coincide with the iPhone's anchor alarm. That is accepted: it is
  one short routine tap on another device, and it cannot mask or silence the iPhone's
  system alarm.
- **A tap cut short.** A man-overboard or "Turn back" haptic that starts while the
  record's tap is still playing can cut it off, or be delayed by up to WatchKit's
  minimum gap between haptics (about 100 ms). Every routine watch haptic (laps, distance
  alerts, laylines) behaves the same way; it is a platform limit, not one of this alert.
- **The banner** is a live banner like the others ("On screen" under "Spoken cues"): 5 s,
  never over a man-overboard mark or the watch's controls page (the haptic still plays
  there). It is the most important live banner, so a distance alert in the same second
  doesn't replace it. VoiceOver never announces it: an announcement can't be taken back
  once posted, so it could be read over a safety alert that started after it. The banner
  stays an element VoiceOver can reach while it shows, and the record is in the session
  summary. The other live banners are announced as before.
- **The watch's copy.** The watch never computes records from History or calls the API.
  The iPhone sends each sport's record values in its application context (the settings
  path), with the IDs of sessions started in the last 30 days that they include (at most
  300). The iPhone computes them only once History has analyzed every recording, so a
  half-loaded library never sends records that are easier to beat.
  The watch also keeps its own sessions from the last 30 days that the iPhone has not
  included yet (one just recorded there, not yet transferred); they can raise a record
  on the watch but never lower one. With no records from the iPhone (never paired, a newer
  format it can't read, or the sport's first session) there is nothing to beat and no
  alert plays. A session reads the watch's current copy at every fix, so a better record
  the iPhone sends mid-session replaces the one the session started with, and a stale
  copy can miss a record, never announce a false one. Launches with a demo argument
  (such as `-demoSession` or `-demoOffWater`) keep records in memory only: they neither
  read, write nor send stored records.

## Session summary

Track v1 stores the analysis as `summary`, with `analyzerVersion`, bumped whenever a
definition on this page changes. The current version is `1.12.0`. Versions are compared
only for equality, so they need not be consecutive or increasing. In the order they
landed:

- 1.1.0 added the windsurf keys.
- 1.2.0 left vehicle legs out of paddle sessions.
- 1.4.0 replayed with the recorded settings and split credited intervals at lap marks.
- 1.5.0 measured raw v4 elapsed time on the recording device's monotonic clock.
- 1.8.0 bounded distance by Doppler, bridged GPS gaps only when under way, ignored
  untrusted Doppler and pre-start fixes, and stopped speed windows at GPS gaps,
  re-anchors and manual pauses.
- 1.10.0 added sailing results.
- 1.11.0 let speed windows start and end between fixes and changed 5 × 10 s and Alpha 500
  to the run definitions.
- 1.9.0 made paddling moving time follow the stroke rhythm and leave out portages, and
  took heart-rate average and max over moving time only.
- 1.12.0 set the stroke axis's sign from the signal, gave each canoe or SUP stroke the side
  of the nearest paddling orientation instead of toggling it, and made the stroke band,
  axis window and the longest interval that counts as a period follow the cadence. The
  swell gate and the stroke rhythm for moving time (1.9.0) read the cycles this detector
  finds, so they follow these changes: slow paddling makes a rhythm, and an interval
  across a sign decision, like any interval that is not a period, restarts it. With
  1.9.0's swell gate it also decides the sign again after much stronger motion such as
  a carry (gentle strokes after it were on their smaller lobe, where the gate left some
  out).

The summary's keys:

| Key | Meaning |
|---|---|
| `distance` | Distance, m |
| `movingTime`, `elapsed` | Moving time and total time, s. Live and raw v4 replay measure elapsed time on the recording device's monotonic clock. |
| `averageSpeed`, `maxSpeed2s`, `maxSpeed10s` | m/s; left out when unknown |
| `heartRateAverage`, `heartRateMax` | bpm; left out without heart rate |
| `best5x10s`, `best100m`, `best500m`, `bestNauticalMile`, `best1h`, `alpha500` | Windsurfing only, m/s; left out until the session has a span that qualifies (see "Windsurf speed categories") |
| `laps` | Each lap's `start`, `end`, `distance`, `movingTime` and `auto`; empty with no laps |
| `windFrom`, `windSource`, `windResolved` | Sailing with known wind or axis: direction in degrees true, source (`user` or `estimate`), and whether the wind side is known |
| `axisConfidence` | Sailing, when an estimate exists: 0–1 |
| `maneuverCount` | Sailing with known wind or axis: total turns |
| `tackCount`, `gybeCount` | Sailing with a known wind side: counts by turn type |
| `upwindVMG`, `downwindVMG`, `pointing` | Sailing with a known wind side and sufficient observations: VMG in m/s and pointing in degrees |
| `starboardTime`, `portTime` | Sailing with a known wind side: seconds on each tack |
| `axisVMG`, `axisAngle` | Sailing with an estimated axis and unknown wind side: VMG in m/s and angle in degrees, where available |

The track's events are the user's events plus regenerated auto-pause, auto-resume,
auto-lap and sailing maneuver events.

Apple Health's workout builder supplies calories.

