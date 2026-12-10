# On-device AI

MadeGood uses Apple's on-device Foundation Models framework (`SystemLanguageModel`, iOS 26)
on the iPhone. It never uses Private Cloud Compute, a server model or the network for this,
and the watch has no model.

## Availability and the setting

Each on-device feature is **off by default** and has its own device-local setting on the
iPhone (not synced with the watch, since whether the model can run depends on the device).
While the model is unavailable, the feature and its setting are hidden, whatever the
setting says. The model is unavailable when:

- the iPhone isn't eligible for Apple Intelligence;
- Apple Intelligence is turned off;
- the model is still downloading (`modelNotReady`);
- the device's language isn't one the model supports.

`OnDeviceModelAvailability` maps the system's answer, including the language check, for
every on-device feature.

## Ask your logbook (#291)

With **Settings › On-Device AI › Ask Your Logbook** on, History shows an "Ask your logbook"
field. Questions are in plain language, such as "How far did I paddle this month?" or "My
fastest 10 s windsurfing this year".

**What the model sees:**

- the question, up to 300 characters;
- fixed instructions;
- the schema of the query it fills in.

Each question gets a new model session, so nothing carries over from an earlier one.

**What the model never sees:** sessions, summaries, metrics, routes, positions, dates (not
even today's), names, notes or heart rate. It never computes or states an answer.

**What the model does:** it fills in a `LogbookQueryDraft` by guided generation
(`@Generable`, with each name field constrained to the values the app knows):

| Field | Values |
|---|---|
| Topic | the user's own sessions, or weather, which sail or board, other people, advice, other (only the first is answered) |
| Sport | any, paddling (kayak, canoe and SUP), or one sport |
| Metric | distance, moving time, session time, average speed, fastest 2 s and 10 s, average and maximum heart rate, tacks, gybes, the windsurfing speed categories (100 m, 500 m, nautical mile, hour, alpha 500, 5 × 10 s), and the personal records below |
| Aggregation | best (the highest), total (distance, time, tacks, gybes), count (sessions), list |
| Period | all time, the last *n* days, this week, month or year, last month or year, or a span of months (a season), with a year only if the question names one |
| Filters | a minimum distance (km, m, mi or nm) and a minimum moving time |

**What the app does:**

1. `LogbookQuery(draft:)` checks every field. An unknown name, a number out of range, or a
   combination that means nothing (such as a total of speeds) is rejected, and the app says
   "I can't answer that yet" rather than guess. The same answer is given when the model picks
   any topic other than the user's sessions: weather, which sail or board, other people or
   advice. The topic is a choice of names rather than a yes/no field: on the model tried
   (iOS 27.2 simulator), a yes/no field came out the same for every question.
2. Every number in the draft must fall within the range guided generation gives it (days up
   to 3,660, a minimum distance up to 100,000 units, a minimum moving time up to 10,000
   minutes); NaN and infinity are rejected. A year must be from 2000 through the current one,
   the years the period editor offers: the model never sees today's date, and a logbook has
   no sessions in a year still ahead. The check doesn't rely on the model
   keeping to its guides, and duration formatting shows "–" for a value that isn't finite.
3. Periods are resolved on the iPhone against the local calendar, with the same day
   boundaries as History's date filter: every bound is the start of its own day or month
   (`startOfDay`, `dateInterval(of:for:)`), so a day where daylight saving skips midnight
   doesn't shift the next one. "The last *n* days" uses History's "Last 7 Days" and "Last 30
   Days" code. Months and years from the model are Gregorian whatever calendar the iPhone
   uses, and are shown in the iPhone's calendar (September 2025 shows as "September 2568" in
   the Buddhist calendar). History has no model-given years; its presets use the iPhone's
   calendar. A span of months without a year means the latest one that has begun, so in
   February "this autumn" means last September to November.
4. The query is shown as chips, for example "SUP · fastest 10 s · Sep–Nov", so a misread
   question is visible. Each chip can be changed, and the answer is computed again. The
   period chip offers the presets and **Choose Dates…**, which can set any period a question
   can ask for: the last *n* days for any *n*, a season or a span of months in a given or the
   latest year, or custom From and Through days. Apply is off, with the reason shown, while
   the days typed aren't a whole number from 1 to 3,660 or Through is before From; it never
   applies anything but what the sheet shows. Apply uses only the kind on screen (Last Days,
   Months or Dates); edits made under another kind are ignored. With the kind it opened on
   untouched, it keeps the period it opened on, so a preset stays in the iPhone's calendar
   ("This year" in the Hebrew calendar starts at Rosh Hashanah, as in History and Siri).
   Opened on All time, which no field shows, the days field starts empty and Apply waits for
   an edit.
5. `LogbookExecutor` answers from History's stored summaries. It reads only the sessions in
   History; sessions in Recently Deleted are never counted or linked. Sessions still being
   analyzed are left out, and the answer says how many. Values stay SI and are converted to
   display units only for display: the sport's, or for several sports, those most of the
   matching sessions use (after the period and filters), as History's totals do. On a tie
   for best, every tied session is listed.
6. The answer links to its sessions.

**Personal records:** the fastest 1 km, the fastest 5 km and the best upwind VMG come from
the personal records store (#249), not the stored summaries. Until that store provides them
through `LogbookRecordValues`, a question about one shows its chips and "I can't answer that
yet".

## Session debrief (#290)

With **Settings › On-Device AI › Session Debrief** on, the session screen shows two to four
sentences about the session. The model chooses which of the session's computed numbers to
point out and compare; the app checks each choice and writes every sentence. See
[session-debrief.md](session-debrief.md).

## Testing

The model is behind the `LogbookModel` protocol, and `FakeLogbookModel` gives fixed drafts.
Debug demo launches never use the real model: `-demoLogbook` gives the fake, and
`-demoLogbookUnavailable` (or any other demo launch) gives an unavailable model. To try the
real model by hand in a demo launch, add `-realLogbookModel`.
