# Session debrief (on-device)

A prototype (#290): the iPhone's session screen can show two to four short sentences about
a session. Apple's on-device language model (the Foundation Models framework, iOS 26)
chooses what to point out among numbers MadeGood has already computed; MadeGood writes
every sentence. It is off by default, behind
**Settings → On-Device AI → Session Debrief**. It follows the shared rules for on-device
features in [on-device-ai.md](on-device-ai.md).

## On-device only

The app uses `SystemLanguageModel.default` and nothing else: no Private Cloud Compute,
server model, adapter, tool calls or network request. The model runs on the iPhone, and
the debrief is never uploaded, synced, exported or saved to disk. The model's drafts are
cached in memory for the app's run (`SessionDebriefStore`, at most 64), as returned and
unchecked, keyed by the session ID and a hash of the input, so reopening a session doesn't
ask the model again. A trim or a change to the analysis changes the hash and
asks for a new draft. Changing units does not: the card checks the cached draft again in
the new units (see "The check").

The setting is device-local, like Local Conditions: it is not one of the settings synced
with the watch (`SettingsSync`), because the watch has no on-device model and whether the
model can run depends on the iPhone.

## What the model receives

`DebriefInput` (WaterKit, pure Swift) is built from the same analyses the session screen
shows, for the displayed selection (after any trim):

- the sport;
- total time (or the note "There were no pauses." when it equals moving time), moving
  time, distance, average speed, best 10 s and 2 s speeds, and time
  under way (motorboating);
- laps: the lap count, over every lap. Laps shorter than a minute then drop out of the
  rest, with a note: the laps of a minute or more are the ones that get figures (distance,
  moving time and average speed) and the ones that can be ranked, so the model can never
  compare a lap that the ranking left out. Figures are capped at the first 12 of them,
  with a note when there are more; the ranking is not capped, so lap 13 of 21 can be named
  fastest without figures of its own. The fastest (slowest) lap is named only when it
  passes the comparison rule against every other lap: its average speed is at least 5 %
  from each, and reads differently from each in every speed unit the app offers
  (`SpeedUnit.display`, as the card writes it). Laps at 5.0 and 5.1 m/s can't be compared,
  so neither is fastest; a tie at the top, even one only in km/h ("108 km/h" for 30.00 and
  30.11 m/s), means no fastest lap. The ranking runs over every lap the session screen
  lists, short ones and the current lap included, and names only a lap of a minute or
  more: a 40-second lap faster than all the others means no fastest lap, never "lap 2"
  while lap 1 shows faster. It takes two laps of a minute or more to name either;
- windsurfing: speedsurfing bests (5 × 10 s, 100 m, 500 m, nautical mile, hour, Alpha
  500), planing time, the planing share (the analysis's own fraction, `Planing.fraction`,
  never scaled to a percentage and back: 4.6 s of 40 s read "12%" that way while Planing
  time shows "(11%)"), and the estimated gybe count;
- sailing: nothing beyond the facts every sport has. Tacks, gybes, VMG, pointing and the
  time on each tack depend on the wind direction, and the session screen's Moments
  re-analyze them when an Apple Weather wind arrives, so a figure the debrief took earlier
  could disagree with them (it said one turn while Moments listed a tack and a gybe). They
  come back when the debrief reads Moments' own analysis and is redone when it changes;
- every fact comes from the analysis the session screen shows: its metrics, its stroke
  analysis, and `windsurfAnalysis()` without a wind, as the screen's Planing time and
  Estimated gybes;
- paddling: stroke count, average stroke rate, distance per stroke, and the stroke rate in each half of the paddling time
  (`StrokeAnalysis.rateHalves`). The paddling time is the counted cycles' periods laid end
  to end, so a trim, a pause or a sensor gap never moves the halfway point. Each half's rate
  is its strokes over its time, like the average rate, never an average of rolling rates
  (which bleed across the split and can reverse a trend). The side balance is left out: the
  share of strokes "on the side paddled first" depended on which side came first, and after
  a trim it said 20 % where the displayed selection's share was 80 %. A cycle across the halfway point
  is split by time: its strokes go to each half in proportion to the part of its period in
  that half, so the two halves average to the average rate. The session's average rate and
  both halves are one computation (`StrokeAnalysis.rate(strokes:seconds:)`): strokes over
  the measured periods as they are, never rounded first (rounding each period to a
  microsecond reversed 62 then 63 spm), with the rate rounded to a millionth of a stroke per
  minute. That rounding is monotonic, so it never reverses an order, and it removes float
  noise, so a steady cadence gives the same rate in the whole session and in each half
  (67.49999999999999 for 67.5 would read 67 overall and 68 in a half).

Each number is a fact with an ID (`distance`, `lap_2_average_speed`, `stroke_count`), a
label, a kind (distance, duration, speed, count, percent, angle, stroke rate, short length,
lap number) and an SI value. The prompt lists each fact as `id, kind: label = value`, with
the value in the sport's standard units, so the model can compare values.

**Never sent:** positions, fixes, the route, place names, dates, times of day, the session
ID, device names or models, the session's name or notes, heart rate (so the debrief makes
no health statements), and the Apple Weather comparison. `DebriefTests` checks this on the
repository fixture: no fact value equals any fix coordinate, and the encoded input and the
prompt contain no session ID, device model, start time or year.

## Structured output: the model chooses, the app writes

The model writes no text. Guided generation (`@Generable`) returns two to four
observations, each either a **highlight** of one fact or a **comparison** of two facts with a
relation from a closed set (`higher`, `lower`), and a title from a fixed list
(`laps`, or none). Fact IDs are the only strings it returns, and
they are matched exactly against the input.

The first prototype had the model write sentences with `{fact_id}` placeholders and screened
the text for numbers, units, comparisons and out-of-scope wording. Review showed that a text
screen can't be complete: adjacent placeholders made numbers the app never measured
("{tack_count}{gybe_count}" read "62"), a negation or a third value slipped past the
comparison check, and navigation advice passed the word list. Structured output removes
those cases by construction.

## The check

`DebriefCheck` keeps an observation only when:

- every fact ID it names is in the input;
- a comparison names two different facts of the same kind, and not lap numbers;
- the relation holds for the values as the user reads them **in every format and every
  unit setting the app offers** (`alsoShown`: durations as "10:59" and in words, "10 min",
  in History and Statistics; speeds in knots, km/h, mph and m/s; distances and short lengths
  in every distance unit; the planing share as Planing time's locale percentage):
  `higher` or `lower` only when the two read differently everywhere, the first value is
  larger or smaller, and they differ by at least 5 % (`minimumDifference`). Below that, two
  figures may be one rounding apart somewhere (62.4999 and 62.5001 spm read 62 and 63), so
  the direction would rest on rounding. Each formatter rounds monotonically, so when two
  values read differently the raw order is the order the user reads. Anything closer is
  dropped.

There is no "same". Two values that read the same in one place read differently in another:
2.01 and 2.04 m/s are 2.0 m/s both, but 3.9 and 4.0 kn in Ask Your Logbook. Every claim
left is a direction that holds in all of them.

Every figure the card prints uses the exact formatter of the session screen's place for that
fact (`SessionDebriefFormat.text`): durations as the stat tiles and Laps rows ("10:59"), the
planing share as Planing time's locale percentage, from the same fraction ("12%", where
whole percents would say 13 %), and so on. The figures the screen doesn't show (lap average
speeds, the stroke-rate halves) use the formatter of their kind. One property test
(`testEveryAcceptedClaimAgreesWithTheAppEverywhere`) builds random recordings of every
sport, half of them trimmed, analyzes them as the session screen does, and checks random
drafts in every unit setting, in en_US and de_DE. Its expected side never reads a fact: it
is the screens' own formatter calls on the session's own analysis (`LiveDisplay.planing`,
`Formatting.elapsed`, `distancePerStroke`, the Laps rows), for highlights, comparisons and
the fastest and slowest lap.

An observation that fails, or repeats one already kept (the same pair in either order counts
as a repeat), is dropped on its own, and so is a highlight of a fact that a kept comparison
already shows; at most four are kept. With fewer than two left, the
card shows a quiet "Debrief unavailable". The `laps` title needs at least two laps. The check
runs when the card is drawn; since a claim holds in every unit setting or in none, a change
of units never changes the verdict. Model errors
(guardrails, refusals, an exceeded context, an unsupported language) show the same
"Debrief unavailable".

The app then writes each observation from a fixed sentence around the fact's label and its
own formatted value: "Distance: 4.17 km.", "Lap 2 average speed, 7.6 km/h, was faster than
lap 1 average speed, 6.9 km/h." Speeds are faster or slower; distances and durations longer or shorter; counts, percentages,
angles and stroke rates higher or lower. The only title is "Lap session", for a session
with at least two laps: a title that characterizes the session ("Brisk session") would be a
claim nothing checks. So every word and number on the card comes from MadeGood: no number
the app didn't measure, no false comparison, and no advice, safety, health or navigation
wording. What the model still decides is which facts are worth pointing out.

## What the debrief can say

Two kinds of sentence, about these facts only:

| Fact | Kind | Highlight prints | Compared with |
|---|---|---|---|
| Total time, moving time, time under way, planing time, lap moving times | duration | the stat tile's or Laps row's "1:02:03" | other durations, by rule A |
| Distance, lap distances | distance | the stat tile's or Laps row's distance | other distances, by rule A |
| Average, best 10 s and 2 s, speed bests, lap average speeds | speed | the tile's speed | other speeds, by rule A |
| Lap count, estimated gybes, strokes | count | the whole number shown | other counts, by rule A |
| Planing share | percent | Planing time's "(11%)" | nothing (the only one) |
| Average stroke rate, rate in each half | stroke rate | "62 spm" | other stroke rates, by rule A |
| Distance per stroke | short length | the Per stroke tile | nothing (the only one) |
| Fastest and slowest lap | lap number | "lap 3" | never compared; named only by rule A against every other lap |

- **Rule A (comparisons):** "higher" or "lower" (faster, longer and so on) only when the
  two values are at least 5 % apart, read differently in every format and every unit
  setting the app offers, and the raw order agrees.
- **Rule B (figures):** every figure is printed by the session screen's own formatter for
  that fact, from the same value the screen shows.
- **Rule C (sources):** facts come only from the analysis the session screen shows, for the
  displayed (trimmed) selection; nothing that depends on the wind direction, and no side
  balance.

The only title is "Lap session", with two laps or more.

## Availability

The setting and the card are hidden, without a prompt or explanation, unless
`SystemLanguageModel.default.availability` is `.available` and the model supports the
current locale (`supportsLocale()`), mapped by the shared `OnDeviceModelAvailability`
(the same one Ask Your Logbook uses). So they never show on a device that isn't eligible,
with Apple Intelligence off, while the model is downloading, or in an unsupported language.
A stored "on" stays stored; the card returns when the model does.

## When it runs

The debrief is written when the session screen opens with the setting on (once the
analysis is ready): never in the background, never for sessions the user doesn't open.
It does not wait for the card to scroll into view, and scrolling the card away doesn't
cancel it. The analysis behind the input runs off the main actor. Closing the screen
cancels the request and caches nothing. The model is not prewarmed: it is asked as soon
as the screen opens, so a prewarm would save nothing.

The real model cannot run in CI. Unit tests and UI tests use `FakeDebriefModel`: Debug
launches with `-demoDebrief` get a fixed debrief, `-demoDebriefUnavailable` an unavailable
model, and any other demo launch an unavailable one, so tests never depend on the
simulator's Apple Intelligence. `-realDebriefModel` uses the real model in a demo launch,
and `-printDebriefDrafts` appends what it wrote to `debrief-drafts.txt` in the app's
temporary folder (Debug only), to try it by hand.
