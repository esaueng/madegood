# Voyage log entries

A voyage keeps a log: entries with a time, the boat's last saved position, a free-text
note and optional readings (wind speed and direction, barometer, sails and reefs, engine,
course and speed, sea state). Like the rest of Voyages, the log exists only in Debug
builds until Phase 5 ships. The stored format is in
[formats.md](formats.md#voyage-library-iphone).

This is the first slice of #122. One-tap and hourly automatic entries, barometer sampling,
voyage stats, PDF and CSV export, and syncing log entries are still to come there.

## Typed entries

**Type Entry** opens a form. Speeds are entered in the user's speed unit, or kn, m/s, km/h,
mph or a Beaufort force; directions in degrees true; the barometer in hPa. Everything is
stored in SI.

## Spoken entries

Hold **Hold to Speak** (a large target, for wet hands) and say the entry, for example
"Reefed the main, wind 15 knots southwest, barometer 1012". Releasing it ends listening,
which also stops on its own after 60 seconds. With VoiceOver, double-tap to start and again
to finish. Leaving the voyage screen, sending the app to the background, a call, an alarm
or another app taking the audio, or a route change (headphones plugged in or out) ends
listening without keeping what was said.

Safety comes first:

- Listening can't start while a man-overboard mark is active or the anchor alarm is
  alarming. Type the entry instead.
- A man-overboard mark (including one from the watch), the anchor alarm or any other
  safety haptic ends listening at once and gives the audio back. What was heard so far
  opens for typing.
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
2. **Finding the readings, on the iPhone.** The on-device Foundation Models language model
   (`SystemLanguageModel`, never Private Cloud Compute or a server model) uses guided
   generation to copy, for each field, the words of the transcript that state it, such as
   "15 knots" or "barometer 1012", plus a short note. It never converts a value.
3. **Reading the values, in WaterKit.** `VoyageLogExtraction` drops any words that are not
   in the transcript, then `VoyageLogUnits` reads the number and the unit from the words.
4. **Review.** The entry opens for review before it is saved. Readings the model filled are
   marked **Unconfirmed**, and the entry can't be saved until each one is confirmed, edited
   or cleared. **Confirm All Readings**, at the top of the form and again by Save, confirms
   them in one tap. The raw transcript is always saved with the entry and is never edited.
   Editing one field changes only that field: the others keep their stored values exactly.
   A field counts as changed only when its text differs from what was first shown, so
   clearing a reading and typing the same text again leaves it unconfirmed, with its
   exact stored value (a north-northeast wind stays 22.5°T, though it shows as 22).

### Units

Units are always explicit. Wind and boat speeds in kn, m/s, km/h or mph are converted to
m/s. A Beaufort force ("force 5", "F5") is stored as the midpoint of its range and marked as
converted and approximate. Pressures in hPa, mbar, kPa or inches of mercury are converted to
pascals. Directions are degrees true.

When the words are ambiguous, the field stays empty and the words go into the note:

- a number without a unit ("wind 15"), a range ("15 to 20 knots") or two readings;
- degrees without a reference ("220"), or a magnetic or compass bearing, since MadeGood has
  no declination model;
- a value outside a plausible range;
- a sign, a leading decimal point, a fraction or an estimate ("-5 knots", ".5 knots",
  "minus five", "five and a half", "about 15 knots", "15ish"), or a gust or a bound
  ("gusting 20", "over 20 knots", "up to 20", "20 knots maximum").

The words around the model's span count too, punctuation included: "10 knots" taken
from "5-10 knots", "2 knots" from "1/2 knots", "20 knots" from "20 knots maximum" or
"25 knots" from "gusting 25 knots" is not read. The field stays empty and the clause it
was said in goes to the note.

Two conventions are applied rather than guessed: a named compass point ("southwest", "SW")
is a true direction, and a bare barometer reading from 900 to 1100 is in hPa, the only
pressure unit with readings in that range.

### Fallbacks

- **No Apple Intelligence** (an unsupported iPhone, Apple Intelligence off, the model not
  ready, or an unsupported language): the entry is saved with the transcript only, and
  readings can be typed.
- **No microphone permission, no on-device speech for the language, or a speech error:** the
  form opens for typing, with the reason.

## What stays on the iPhone

Audio is used only while listening and is never saved or sent. The transcript, the
readings and the position are saved in the voyage library on the iPhone, which is excluded
from backup. Nothing in the log is uploaded: private voyage sync and live sharing send legs
and positions only.

The iPhone asks for the microphone the first time the user holds Hold to Speak. The
microphone and speech-recognition purpose strings are in Debug builds only, like Voyages.
