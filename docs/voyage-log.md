# Voyage log entries

A voyage keeps a log: entries with a time, the boat's last saved position, a free-text
note and optional readings (wind speed and direction, barometer, sails and reefs, engine,
course and speed, sea state). Like the rest of Voyages, the log exists only in Debug
builds until Phase 5 ships. The stored format is in
[formats.md](formats.md#voyage-library-iphone).

Typed and spoken entries were the first slice of #122; one-tap and hourly entries with the
iPhone barometer are the second, voyage stats the third, and export the last. The log
syncs with the voyage to the user's other iPhones (#123, docs/device-sync.md).

## One-tap and hourly entries

**Quick Entries** above the log saves an entry with one tap, in large buttons for wet
hands: Engine On (or Engine Off, the opposite of the last engine state the log gave), Reef,
Shake Out, Sail Change, Waypoint and Watch Change. "Logged: …" with **Undo** confirms it;
Undo deletes that entry. An entry can be edited afterwards like any other, and keeps its
event.

Each one-tap entry saves (`VoyageQuickLog.entry`, in WaterKit):

- the event (`kind`) and the time;
- during this voyage's active leg, the last fix as its position, and the course and speed
  over the last minute: the mean Doppler speed, and the circular mean of the courses of
  fixes moving at least 0.5 m/s, with no course below that mean speed. Nothing is derived
  from position differences;
- the barometer, if the iPhone read it in the last 10 minutes;
- for Engine On and Off, the engine state; for Reef, one more reef than the last entry
  that gave the reefs (1 if none did); for Shake Out, one fewer, never below a full main.

**Hourly Entries** (on unless turned off, in Quick Entries) adds an entry with the same
position, course, speed and barometer once each hour of local time while a leg records: on
the first fix after the hour, unless the voyage already has an hourly entry from that
hour or the leg started in it. Hours missed while nothing recorded aren't filled in.

### The barometer

While a leg records, the app reads the iPhone's barometer (`CMAltimeter`). It saves the
pressure at the phone, not reduced to sea level; on deck that is within a few tenths of a
hectopascal of it. iPhones without a barometer, or without Motion & Fitness access, save
entries without a reading.

Known limits:

- The Motion & Fitness prompt still names only paddle strokes. It must mention the
  barometer before Voyages ship in Release (#138).
- Wind from instruments or Apple Weather isn't added yet: instruments are Phase 6, and
  Apple Weather needs a connection a boat usually lacks.
- The watch makes one-tap entries too (#126, docs/voyage-recording.md, "On the watch"),
  saved by the iPhone as above. An entry the watch queued while the iPhone was out of reach
  and that arrives over two minutes late has no position, course or speed: the iPhone keeps
  only its last two minutes of fixes for them.

## Voyage stats

**Voyage Stats** on a voyage with legs (`VoyageStats`, in WaterKit) shows, in the sailing
units:

| Stat | How it is counted |
|---|---|
| Distance | Along each leg's saved positions. A stretch across a capture gap, or between two fixes both below 0.4 m/s (stopped, so GPS jitter), adds nothing. |
| Time under way | Each leg from its start to its end; an active leg up to now. |
| Under engine | The legs' time while the log says the engine is on: from an entry that gives it on (Engine On, or a typed or spoken engine reading) to the next that gives it off. The engine counts as off until an entry says it is on. |
| Under sail | The rest of the time under way. |
| Average speed | The time-weighted mean of the saved GPS (Doppler) speeds, over intervals of at most 90 s within a leg, not across a capture gap. |
| Max speed | The best mean GPS speed over any minute within a leg, not across a capture gap: a windowed best, never one fix. Saved fixes are 5 to 8 s apart under way, so a shorter window would rest on one or two of them. |
| Nights at sea | Local midnights passed during a leg. |
| Day's runs | Distance per noon-to-noon day in local time, for each day a leg was under way in. A stretch across noon is split by time. |

Speeds are never derived from positions. The stats read every leg's saved positions when
the screen opens.

## Export

**Export** on the voyage screen shares a file through the share sheet (AirDrop, Files,
Mail). Its menu says first that exports contain precise locations and times. The file is
written to the app's temporary exports folder and deleted when the share sheet closes.

| Item | File | What it holds |
|---|---|---|
| Log as PDF | `<voyage> log.pdf` | The voyage's name and dates, the stats and day's runs above, then every entry oldest first: local time, what a one-tap entry logged, the position in degrees and decimal minutes, the readings, the note, a spoken entry's transcript and whether readings are unconfirmed. Sailing units, local time; US Letter where the locale uses US units, A4 elsewhere. |
| Log as CSV | `<voyage> log.csv` | One row per entry, SI and UTC, for spreadsheets (formats.md, "Voyage export"). |
| Track as GPX | `<voyage>.gpx` | A track per leg, split at capture gaps, and a waypoint for each entry with a position (formats.md, "Voyage export"). |

PDF needs a leg or an entry, CSV an entry, GPX a leg. An active leg exports up to its
latest saved position.

## Typed entries

**Type Entry** opens a form. Speeds are entered in the user's speed unit, or kn, m/s, km/h,
mph or a Beaufort force; directions in degrees true; the barometer in hPa. Everything is
stored in SI.

## Spoken entries

Hold **Hold to Speak** (a large target, for wet hands) and say the entry, one reading per
sentence and nothing else in that sentence, for example "Wind 15 knots from southwest.
Barometer 1012. Two reefs." Releasing it ends listening, which also stops on its own after 60 seconds. With VoiceOver, double-tap to start and again
to finish. Leaving the voyage screen or sending the app to the background ends listening
without keeping what was said. Anything else that ends it early keeps what was heard so
far and opens it for review as the entry's transcript: a call, an alarm or another app
taking the audio, a route change (headphones plugged in or out), a safety event, or a
transcription error.

Safety comes first:

- Listening can't start while a man-overboard mark is active or the anchor alarm is
  alarming. Type the entry instead. The capture reads that state itself right before it
  activates the audio session and again right before it starts the microphone, so an alarm
  that started while speech was getting ready never has its audio taken.
- A man-overboard mark (including one from the watch), the anchor alarm or any other
  safety haptic ends listening at once and gives the audio back. The app observes the
  man-overboard and anchor alarm state, so this happens as soon as it changes. What was
  heard so far opens for typing.
- Haptics and system sounds stay on while listening (iOS mutes them while recording by
  default), so a safety buzz is never lost.

Spoken cues are held while listening. A cue that is speaking when the button is held
stops first and gives its audio back, so it is neither heard over the entry nor
transcribed. A cue due while listening isn't spoken; its banner shows "Cue muted: voice
log entry", and it leaves the audio session alone. A safety cue is never cut off: hold
the button again when it ends. While listening, other apps' audio is lowered.

1. **Transcription, on the iPhone.** Speech's `SpeechTranscriber` with `SpeechAnalyzer`
   (iOS 26), which runs only on the device. Server recognition is never used. If the
   language's speech assets are not installed, the app offers to download them once; after
   that, transcription works offline. The audio is not saved.
2. **Reading the fields, in WaterKit.** `VoyageLogExtraction` reads a small closed
   grammar from the transcript: one fixed phrase per field (below). No language model
   chooses words or numbers. Anything outside the grammar stays in the note.
3. **Review.** The entry opens for review before it is saved. Readings read from speech are
   marked **Unconfirmed**, and the entry can't be saved until each one is confirmed, edited
   or cleared. **Confirm All Readings**, at the top of the form and again by Save, confirms
   them in one tap. Nothing spoken is lost: the note starts as the whole transcript, word
   for word, whatever the readings, and the raw transcript is also saved with the entry and
   is never edited.
   Editing one field changes only that field: the others keep their stored values exactly.
   Editing a reading and putting the shown text back leaves it unconfirmed, with its exact
   stored value (a north-northeast wind stays 22.5°T, though it shows as 22). Emptying a
   reading (Clear, or deleting its text) drops the spoken value for good: whatever is
   typed there afterwards is your own value. Confirm All confirms only the readings that
   still hold spoken values.

### What voice entry can fill

This is the closed list. A field fills only from its phrase; anything else said stays in
the note (the whole transcript) for typing.

| Field | Phrase | Example |
|---|---|---|
| Wind speed | `wind [speed] <N> knots` | "wind 15 knots", "wind speed twelve kn" |
| Wind speed (Beaufort) | `wind force <N>`, N from 0 to 12 | "wind force 5" |
| Wind direction | `from <direction>` right after either wind phrase, or `wind from <direction>` | "wind 15 knots from southwest", "wind from N.E." |
| Barometer | `barometer <N> [hPa \| millibars \| inches]`, `pressure <N> (hPa \| millibars \| inches)` | "barometer 1012", "pressure 1009 millibars", "barometer 29.92 inches" |
| Course | `course <N> [degrees] true`, `heading <N> [degrees] true` | "course 270 true", "heading two seven zero degrees true" |
| Boat speed | `[boat] speed <N> knots` | "boat speed 6.5 knots" |
| Reefs | `<N> reefs`, `reef <N>`, N from 0 to 4 | "two reefs", "reef 1" |
| Engine | `engine (on \| off \| running \| stopped)`, or `motor …` | "engine off" |
| Sea state | `sea [state] <Douglas name>`, `<Douglas name> sea` | "sea moderate", "very rough seas" |

- `<N>` is digits, with an optional decimal point and thousands comma ("7.5", "1,013"), or
  a whole number in words, read to its last word: "twenty five" is 25, never 5; "one zero
  one two" is 1012; "seven point five" is 7.5. "And" belongs to a number only right after
  "hundred" or "thousand" ("one hundred and twelve" is 112, "one thousand and twelve" is
  1012); anywhere else it ends the number, so "wind twenty and five knots" fills nothing.
  A number in words must be one of its value's own spoken forms: standard English, with
  or without that "and", or its digits one by one ("one two zero", with "zero" or "oh"
  for 0, and "niner"), with leading zeros only to make three digits, as in a bearing
  ("zero four five"). Anything else the words could be read as, such as "twenty zero",
  "zero five", "ten five" or "one hundred and twenty zero", is no number, so the field
  stays empty. Digits work the same way: no leading zeros except a three-digit bearing
  ("045"), no trailing zeros after the point ("15.0"), and a thousands comma only in its
  place in a barometer reading ("1,013"; not "0,010", "10,12" or "1,0,12").
- A direction is a compass point ("southwest", "south west", "south southwest", "SW",
  "N.E."), with an optional "the" after "from", or `<N> [degrees] true`.
- A bare barometer reading from 900 to 1100 is hPa, the only pressure unit with readings
  in that range; "pressure" always needs its unit. "inches" may be followed by "of
  mercury".
- After the number, only the units listed below may follow; any other word leaves the
  field empty ("Barometer 1012 pascals", "Wind 15 kns").

The closed word lists. A phrase takes these words and no others (a test checks the code
against this list):

- Keywords: wind, speed, force, from, the, barometer, pressure, course, heading, true,
  boat, reef, reefs, engine, motor, on, off, running, stopped, sea, seas, state, of,
  mercury
- Knot spellings: knots, knot, kn, kt, kts
- Pressure units: hPa, hectopascals, mb, mbar, millibars
- Inch units: inches
- Degree units: degrees
- Magnetic references: magnetic
- Douglas names: calm, smooth, slight, moderate, rough, very rough, high, very high,
  phenomenal

"Wind speed force 5", "Wind 15 kns", "Baro 1012", "1 reef", "Wind from southwesterly",
"Course 270° true" and "Course 270 deg true" fill nothing. Other spellings of a field's
units ("kns", "inHg", "deg", "mag") still count as naming the field in another sentence.

Never filled by voice: the sail plan, a magnetic course or bearing (MadeGood has no
declination model), a reef count implied by words ("full main", "second reef"), and any
value outside a plausible range (wind over 80 m/s, boat speed over 50 m/s, a barometer
outside 850 to 1100 hPa, a reef count over 4).

A field fills only when all of these hold; otherwise it stays empty:

- **The sentence is the phrase alone.** The phrase's sentence holds the phrase (with
  `from <direction>` after a wind phrase, and a listed unit) and its end, and nothing else:
  no other word or number, and no mark of any kind (a comma, a dash, a slash, a bracket, a
  quote, a colon, an ellipsis, "~", "+"). It is not a question. "Wind 15 knots from
  southwest." and "Barometer 1012." fill; "Wind 15 knots, nice day.", "Engine off the boat
  for servicing", "One reef — ahead", "Engine on / off", "Wind five/six knots", "Barometer
  29.92 inches (of water)" and "Wind 15 knots gusting 25" fill nothing.
- **One phrase.** Its phrase is said exactly once in the whole transcript, counting every
  spelling: "Wind 15 knots. Wind 15knots" fills nothing.
- **Nothing else said about it.** None of the field's words appears in any other sentence,
  with or without a number: its keywords (wind, breeze, force, Beaufort; barometer, baro,
  pressure; course, heading, bearing; speed; reef, reefs, reefed, reefing; engine, motor,
  motoring; sea, seas, swell, waves and the Douglas names), its units (knots and the other
  knot spellings; hPa, millibars, inches, mercury, pascals, kPa, bar, psi, torr, mmHg;
  degrees), its references (true, magnetic), a bare number from 900 to 1100 (for the
  barometer), or a compass point (for the wind direction). "Wind 15 knots. Now 20 knots"
  leaves the wind empty, and "Course 180 true. Magnetic, correction." leaves the course
  empty. Words joined by a dash or slash count as separate words here, so "Wind-speed
  15-knots" repeats the wind phrase. A word with an apostrophe (straight or curly) also
  counts as the word before it: "Engine on. Motor's stopped." leaves the engine empty, and
  so do "wind's", "baro's", "heading's", "speed's", "reef's", "sea's" and the rest. A phrase
  never takes one: "Engine's on" fills nothing.
- **What was said is a form of what was read (the round trip).** This is the last check,
  and it trusts none of the reading before it. From the value a phrase read, MadeGood
  writes out every sentence the grammar accepts for exactly that value: each keyword and
  unit spelling, the number in digits, in words and digit by digit, and the compass
  point's names and abbreviations. The sentence as it is in the transcript must be one of
  them. The only allowed differences are case in A to Z, curly apostrophes, runs of
  spaces, spaces at either end, and its end mark (. ! ? or ;) when it ends in exactly one.
  So "WIND 15 KNOTS FROM SOUTHWEST" fills, but these fill nothing: a lookalike letter (the
  Kelvin sign "K" in "15 Knots", "ſ", "ﬁ", "ı", "İ", a Cyrillic "о"), "Wind force 0,010",
  "01 reefs", "Wind 15.0 knots", "Course 0180 true", dotted words other than a compass
  abbreviation ("Course 180 t.r.u.e.", "Wind 15 k.n.o.t.s.", "Engine o.n."), a tab, and
  more than one end mark, an abbreviation's point included ("Wind 15 knots!!", "Wind 15
  knots .", "Wind from N.E.!").

Only these characters are read: ASCII letters and digits, the space (U+0020), apostrophes
(curly ones read as straight), the ends . ; ! ?, the comma and "°" (read as the word
"degrees", which no phrase takes). This is an allowlist. Every other character is a
blocking mark: a tab, a line break or any other whitespace or control character, a dash or
slash (also between words), a bracket, a quote, a colon, "~", "+", a bullet, an ellipsis,
a leader ("‥", "․"), a full-width or ideographic point ("．", "。"), a full-width letter, a
non-breaking space, an accented letter, and any other punctuation or symbol. A blocking
mark is never an end. It blocks every sentence it touches: the one it is in, and the ones
on either side when only ends or spaces separate them ("Wind 15 knots… or so", "Wind 15
knots. ‥ or so.", "Engine off. … Sea calm", "Engine off.", a tab and "Sea calm.", and
"Wind 15 knots…" or "Engine off" and a tab at the very end all fill nothing).
Compatibility characters are not folded into their plain twins first: "．" blocks rather
than ending a sentence. An ellipsis is a "…" or any two or more points, with or without
spaces between them, and it is found before anything else, so it takes the point of an
abbreviation, a number or an end next to it: "Wind from N.E.. or variable", "Wind 15 knots
. . . or so", "Barometer 1012. . falling" and "Wind 15 knots. ." fill nothing.

Sentences end at . ; ! ?, not at line breaks (which block), not at commas, and not at
the point in "29.92", ".5" or an abbreviation ("approx.", "N.E."). A run of ends ("!?",
"?!", "!!") is one end, and the sentence is a question if the run has a "?"; a phrase's
sentence still fills only with one end mark. Dotted single letters are joined only into
a compass abbreviation ("N.E.", "s.s.w."); other dotted letters block their sentence. A
transcript with no punctuation is one sentence. The app's speech transcript appends each
finished result as the recognizer returns it and adds no line breaks of its own.

Rejecting too much is the safe failure: an empty field to type into, with the words in the
note. "Wind 15 knots, two reefs" fills neither; "Wind 15 knots. Two reefs." fills both.
Speeds are stored in m/s, pressures in pascals and directions in degrees true. A Beaufort
force is stored as the midpoint of its range and marked as converted and approximate.

### Fallbacks

- **Nothing in the grammar** (or listening ended early, so the last words may be cut off):
  the entry opens with the transcript as its note and no readings, ready to type them.
- **No microphone permission, no on-device speech for the language, or a speech error:** the
  form opens for typing, with the reason.

## What stays on the iPhone

Audio is used only while listening and is never saved or sent. The transcript, the
readings and the position are saved in the voyage library on the iPhone, which is excluded
from backup. With device sync on, each entry goes to the user's other iPhones end-to-end
encrypted, as sessions do (docs/device-sync.md). Otherwise nothing in the log leaves the
iPhone unless the user exports it ("Export").

The iPhone asks for the microphone the first time the user holds Hold to Speak. The
microphone and speech-recognition purpose strings are in Debug builds only, like Voyages.
