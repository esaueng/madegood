# Session debrief (on-device)

A prototype (#290): the iPhone's session screen can show two to four short sentences about
a session, written by Apple's on-device language model (the Foundation Models framework,
iOS 26) from numbers MadeGood has already computed. It is off by default, behind
**Settings → Debrief → Session Debrief (On-Device)**.

## On-device only

The app uses `SystemLanguageModel.default` and nothing else: no Private Cloud Compute,
server model, adapter, tool calls or network request. The model runs on the iPhone, and
the debrief is never uploaded, synced, exported or saved to disk. Drafts are cached in
memory for the app's run (`SessionDebriefStore`, at most 64), keyed by the session ID and
a hash of the input, so reopening a session doesn't ask the model again. A trim, a wind
edit or a change to the analysis changes the hash and writes a new debrief. Changing units
does not; the cached draft holds placeholders, not values.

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
- laps: count, and each lap's distance, moving time and average speed (at most 12), plus
  the fastest and slowest lap when at least two last a minute or more;
- windsurfing: speedsurfing bests (5 × 10 s, 100 m, 500 m, nautical mile, hour, Alpha
  500), planing time and share, and the estimated gybe count;
- sailing: where the wind direction came from (entered or estimated); with a known side,
  tack and gybe counts with their average duration, speed loss and turn angle, VMG upwind
  and downwind, pointing angle, and time and distance on each tack; with only the axis
  known, the same figures for tacks and gybes together, and VMG and angle along the axis.
  The sailor's entered wind is used; the Apple Weather comparison is not;
- paddling: stroke count, average stroke rate, distance per stroke, the share of strokes
  on the side paddled first, and the average stroke rate in each half of the session.

Each number is a fact with an ID (`distance`, `lap_2_average_speed`, `tack_count`), a
label, a kind (distance, duration, speed, count, percent, angle, stroke rate, short length,
lap number) and an SI value. The prompt lists each fact as `{id}: label = value`, with the
value in the sport's standard units, so the model can compare values.

**Never sent:** positions, fixes, the route, place names, dates, times of day, the session
ID, device names or models, the session's name or notes, heart rate (so the debrief makes
no health statements), and the Apple Weather comparison. `DebriefTests` checks this on the
repository fixture: no fact value equals any fix coordinate, and the encoded input and the
prompt contain no session ID, device model, start time or year.

## The number check

The model never writes a number. Guided generation (`@Generable`) returns sentences with
`{fact_id}` placeholders and an optional title, and `DebriefCheck` decides whether any of
it is shown:

- two to four sentences, each at most 240 characters;
- every placeholder is well formed and names a fact in the input;
- outside placeholders: no digits, number words (`two`, `third`, `twice`, `dozen`), units
  (`km`, `knots`, `seconds`, `%`, `°`), or ordinals that pick out a lap, tack or split
  (`second lap`). "First half" and "second half" are allowed: the halves are facts;
- comparisons agree with the numbers: a comparative or change word (`faster`, `higher`,
  `dropped`, `rose`, `evenly`, `matched`, …) needs two placeholders of the same kind in
  the sentence, written in the order the word claims (`{lap_1_average_speed} was faster
  than {lap_2_average_speed}`), and "equal" words need values that read the same. A
  shorter duration counts as faster. Mixed directions in one sentence fail;
- no coaching, safety, medical or navigation wording (`should`, `try`, `safe`, `heart`,
  `navigate`, `next time`, …).

Any failure drops the whole debrief, and the card shows a quiet "Debrief unavailable":
never a wrong or invented number. The app then fills each placeholder with the fact's
value, formatted as elsewhere in the app, in the user's units. A suggested title must
pass the same word checks and have no placeholders; a title that fails is dropped on its
own. Model errors (guardrails, refusals, an exceeded context, an unsupported language)
show the same "Debrief unavailable".

What the check cannot catch: a placeholder used for the wrong thing ("{distance} of
moving time"), or a claim that isn't a comparison but still misreads a value. The prompt
asks for neither, and the card's footer says the wording can be imperfect. The comparison
check was added after trying the real model, which wrote checked-but-false sentences such
as one value being higher than an identical one.

## Availability

The setting and the card are hidden, without a prompt or explanation, unless
`SystemLanguageModel.default.availability` is `.available` and the model supports the
current locale (`supportsLocale()`). So they never show on a device that isn't eligible,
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
