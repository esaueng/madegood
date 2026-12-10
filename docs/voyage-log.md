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
2. **Finding the readings, on the iPhone.** The on-device Foundation Models language model
   (`SystemLanguageModel`, never Private Cloud Compute or a server model) uses guided
   generation to copy, for each field, the words of the transcript that state it, such as
   "15 knots" or "barometer 1012". It never converts a value or writes the note.
3. **Reading the values, in WaterKit.** `VoyageLogExtraction` drops any words that are not
   in the transcript, then `VoyageLogUnits` reads the number and the unit from the words.
4. **Review.** The entry opens for review before it is saved. Readings the model filled are
   marked **Unconfirmed**, and the entry can't be saved until each one is confirmed, edited
   or cleared. **Confirm All Readings**, at the top of the form and again by Save, confirms
   them in one tap. Nothing spoken is lost: the note starts as the whole transcript, word
   for word, whatever the readings, and the raw transcript is also saved with the entry and
   is never edited.
   Editing one field changes only that field: the others keep their stored values exactly.
   Editing a reading and putting the shown text back leaves it unconfirmed, with its exact
   stored value (a north-northeast wind stays 22.5°T, though it shows as 22). Emptying a
   reading (Clear, or deleting its text) drops the model's value for good: whatever is
   typed there afterwards is your own value. Confirm All confirms only the readings that
   still hold the model's values.

### Units

Units are always explicit. Wind and boat speeds in kn, m/s, km/h or mph are converted to
m/s. A Beaufort force ("force 5", "F5") is stored as the midpoint of its range and marked as
converted and approximate. Pressures in hPa, mbar, kPa or inches of mercury are converted to
pascals. Directions are degrees true.

When the words are ambiguous, the field stays empty (the words are in the note, which is the
transcript):

- a number without a unit ("wind 15"), a range ("15 to 20 knots") or two readings;
- degrees without a reference ("220"), or a magnetic or compass bearing, since MadeGood has
  no declination model;
- a value outside a plausible range;
- a sign, a leading decimal point, a fraction or an estimate ("-5 knots", ".5 knots",
  "minus five", "five and a half", "about 15 knots", "15ish"), or a gust or a bound
  ("gusting 20", "over 20 knots", "up to 20", "20 knots maximum").

A hedge reaches the whole sentence. A number, said or implied ("southwest", "full main" is
0 reefs, "a reef" is 1), fills its field only if nothing anywhere in the sentence it was
said in makes it a range, an alternative, an estimate, a bound, a gust or a guess: "to",
"or", "between", "about", "~", "+", "at least", "over", "gusting", "maybe", "possibly" and
the like, or a dash or slash joining numbers ("5-10", "1/2") or cutting the span from a
word ("southwest" from "south-southwest"). Sentences end at . ; ! ? and line breaks, not at
commas: "Maybe a bit more, 15 knots" leaves the wind empty, and "Wind 15 knots; maybe we'll
tack later" reads it. This rejects some plain readings that share a sentence with a hedge
("15 knots gusting 25" leaves the mean wind empty too); the safe failure is an empty field
to type into. A span the model gives must be said exactly once: one said twice, or not at
all, leaves its field empty. A dash that isn't a range ("F-5", "a 15-knot breeze") still
reads.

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
