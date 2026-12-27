# App Store review materials (draft)

> [!IMPORTANT]
> Draft for the owner to confirm. Everything here comes from reading the code at the
> time of writing (PLAN.md §8 Phase 4, §11). Check it against the build you submit, and
> against Apple's current App Store Connect questions, which change from time to time.
> Nothing here has been submitted.

## Open items before submission

These came up while drafting. Each one would change an answer below or is likely to
get a rejection.

| # | Item | Why it matters |
|---|---|---|
| 1 | ~~No in-app account deletion.~~ Obsolete (#336): there are no accounts, so there is nothing to delete on a server. Recordings live on the user's devices and are deleted there (swipe a session, or delete the app). | Guideline 5.1.1(v) applies only to apps that support account creation. |
| 2 | ~~Sign in with Apple tokens are not revoked on deletion.~~ Obsolete (#336): the app no longer offers Sign in with Apple and has no `com.apple.developer.applesignin` entitlement. | Apple asks apps to revoke tokens they hold when an account is deleted. |
| 3 | ~~No privacy policy.~~ Done: the website serves it at `/privacy`, linked from the landing page footer and iPhone Settings → About → Privacy Policy (`MADEGOOD_SITE_URL` in `Config/MadeGood.xcconfig`). Use `<site>/privacy` as the App Store Connect privacy policy URL. | Required in App Store Connect for every app, and for HealthKit apps in particular. |
| 4 | ~~No privacy manifest.~~ Done: `App/Resources/PrivacyInfo.xcprivacy` and `Watch/Resources/PrivacyInfo.xcprivacy` declare tracking off, no collected data (the label below is Data Not Collected), and the required-reason APIs in use: UserDefaults (CA92.1), system boot time via `ProcessInfo.systemUptime` (35F9.1 for on-device timers; 8FFB.1 for the absolute timestamps calculated from it, sample timestamps, clean stop timestamps and clock anchors in each recording, which leave the device with the recording; since raw recording v2 (#87) no file holds the boot-time reading itself, and every way a recording leaves the phone sends version 2 or later only: Share raw recording (#87) and Export All Recordings (#91), which converts an older recording first; device sync converts one the same way before sealing it, #371) and file timestamps of the app's own recordings (C617.1). No disk-space or active-keyboard APIs are used; the widget extensions use none of these APIs. | Apps that use required-reason APIs must declare a reason in a privacy manifest. |
| 5 | ~~TestFlight builds have no sync.~~ Obsolete (#336): there is no MadeGood server, so the archive carries no server address. Device-to-device sync (#340, #342) has since merged and ships in the first App Store release; item 20 covers the listing and notes. | The listing, review notes and label below describe what the build does. |
| 6 | ~~Health permission strings.~~ Done: the Health, motion and location strings in `Project.swift` now say what the app does (saves workouts with route and heart rate; motion counts paddle strokes). | Reviewers check that purpose strings describe what the app actually does (5.1.1(i)). |
| 7 | ~~No full data export.~~ Done: iPhone Settings → Your Data → Export All Recordings zips every recording on the phone, and each session shares as GPX. There is no server copy to export. | Not an App Store requirement; the privacy policy describes it. |
| 8 | ~~Listing copy predates #77–#102.~~ Done: [Listing](#listing) has the final name, subtitle, promotional text, description, keywords, URLs and What's New, with character counts. It covers the start line (#77), iPhone man-overboard (#81), public profiles and route previews (#95, #96; removed again with sharing, item 17), heart-rate zones (#97), windsurf planing and gybes (#100), the anchor alarm (#101) and stroke intervals (#102), and leaves out Voyages. | Metadata must describe what the build does (2.3.1). |
| 9 | ~~Purpose strings predate the start line, iPhone man-overboard and the anchor alarm.~~ Done: both location strings in `Project.swift` name start-line pings and man-overboard marks, and the iPhone one names the anchor alarm; the AlarmKit string names the GPS backup alarm; the Health read string names heart-rate zones; the motion string says the samples stay on the device. | 5.1.1(i), as item 6. |
| 10 | ~~Label and policy predate public profiles, route images and rate limiting.~~ Obsolete (#336): the server, public profiles and route images are gone. The label below is **Data Not Collected** and `/privacy` describes the on-device app. | The label and the policy must match what the app does. |
| 11 | ~~No support page.~~ Done (#136): https://madegood.app/support has the contact address support@madegood.app (forwarding tested by the owner), GitHub issues, common questions and the navigation notice. It is the Support URL below. | App Store Connect requires a Support URL that leads to a way to contact the developer. |
| 12 | **Voyages are in Release builds again, for TestFlight.** #138 hid them for the first App Store release; since TestFlight 1.1, `MADEGOOD_VOYAGES` is set in Release too ([releasing.md](releasing.md#voyages)), so the phone can be checked on a real passage. The purpose strings describe Voyages; the [listing](#listing), the [review notes](#review-notes-draft) and the App Store screenshots (`-releaseTabs`) still leave them out. Before submitting a build with Voyages for review, describe Voyages in all three and recheck the NOAA note under the label, or hide Voyages in Release again. | Metadata must describe what the build does (2.3.1). |
| 13 | ~~The iPhone sends weather requests to a non-Apple weather service.~~ Done (#137): local conditions and the sailing wind comparison use Apple WeatherKit on the device with a 0.1° grid cell. Since #141 the iPhone keeps WeatherKit answers only in a purgeable cache in Library/Caches with entry caps (reused for up to 15 minutes for conditions, 1 hour for forecast wind and 24 hours for historical wind; expired entries stay until the app's cleanup at launch or foreground, or iOS purges the cache) and removes the entries older versions stored in preferences; this document and `/privacy` describe that. One-time setup: enable WeatherKit on the iPhone App ID ([releasing.md](releasing.md#enable-apple-weather-on-the-iphone-app-id)). Live WeatherKit answers and the attribution assets are still unverified on a signed build. | The label and the policy below assume WeatherKit for all weather. |
| 14 | **App Review needs a screen recording of a real session.** The demo modes (`-demoSession`, `-demoOCS`, `-demoOffWater`) are Debug-only (`DemoFeed.isEnabled` is `false` in Release), and tacks, gybes, planing, strokes and the start line's time to burn and line bias cannot be shown on land. Record a real session on the water with the Release build and attach it in App Store Connect → App Review Information → Attachment (or link it in the notes). Don't show the precise location of a home or other private place. | Without it, a reviewer can check only speed and distance (2.1, completeness). |
| 15 | ~~Confirm Cloudflare's production settings.~~ Obsolete (#336): the app sends nothing to a MadeGood server. The website is a static assets-only Worker with observability and Logpush off ([site.md](site.md)); the website section of `/privacy` covers what Cloudflare sees when someone visits it. | The label no longer depends on what the zone retains. |
| 16 | ~~WeatherKit server key and the 4 Worker secrets.~~ Obsolete (#336): the server-side WeatherKit path is gone and all weather comes from WeatherKit on the device. Revoke the old WeatherKit key once the old Worker is retired ([site.md](site.md#the-old-api-worker)). | No server key is needed. |
| 17 | ~~Session sharing and the public web views of sessions and profiles.~~ Removed (#336): there is no server and no web view of a session. A user shares a session only as an exported file through the share sheet, so the label has no **Data shared publicly** entry. | Keeps the app out of location sharing with other people, and the metadata must describe what the build does (2.3.1). |
| 18 | **Add the App Store link when the app is live (owner).** Right after App Review approves the first release and it is on sale, add the `https://apps.apple.com` product URL to `site/public/index.html` ([releasing.md](releasing.md#publish-the-landing-page-download-link)). Until then the landing page says "Coming soon to the App Store" and has no download button. | Otherwise the website keeps saying "coming soon" after launch. |
| 19 | **Answer export compliance for device sync (owner).** `ITSAppUsesNonExemptEncryption` is still `false` in `Project.swift`, set when the app used only HTTPS. Device sync seals records with AES-256-GCM (CryptoKit) and nearby sync runs TLS 1.2 ECDHE-PSK with a pre-shared key derived from the sync key (`NearbyTLS`), both to protect the user's own data ([device-sync.md](device-sync.md)). Decide the answer in App Store Connect and set the key to match before submitting (#369). | A wrong answer can hold the build in review or require the documentation Apple asks for under export compliance. |
| 20 | **The description and review notes leave out device sync.** iCloud and nearby sync (#340, #342) ship in the first App Store release, in iPhone Settings. The [Listing](#listing) description, its PRIVACY paragraph and the review notes predate them. | Metadata must describe what the build does (2.3.1), and a reviewer who finds the Local Network or camera prompt should know why it is there. |

## Privacy nutrition label

**Tracking: No.** The app contains no third-party SDKs, analytics, advertising or
crash reporting, and links no data with other companies' data for advertising. No
`NSUserTrackingUsageDescription`, no IDFA.

Apple's definition: data is "collected" when it is sent off the device in a way that
lets the developer or its third-party partners access it for longer than it takes to
answer the request in real time. Data processed only on the device is not collected,
and Apple adds: "You are not responsible for disclosing data collected by Apple."
([App privacy details on the App Store](https://developer.apple.com/app-store/app-privacy-details/))

**Proposed answer: Data Not Collected.** MadeGood has no server, accounts or uploads
(#336): nothing the apps record reaches the developer. What leaves the devices goes to
Apple or where the user sends it:

- **Apple Weather on the iPhone (#137).** Local conditions (off until the user taps Show
  on the start screen or turns on Settings → Weather → Local Conditions) and the sailing
  session's **Compare with Apple Weather** button use WeatherKit. The phone sends Apple
  only a 0.1° × 0.1° grid cell (`WeatherGridCell`, about 11 km north–south), never the
  fix itself; the comparison also asks for the session's hours. While the start screen
  is shown, local conditions refresh automatically every 15 minutes; turning them on, or
  the card's manual Refresh, fetches sooner. Answers are cached on the phone only
  temporarily, as WeatherKit's terms allow (#141): a purgeable cache in Library/Caches
  (`WeatherDiskCache`) with entry caps. Current conditions are reused for up to 15
  minutes, forecast wind for 1 hour and historical wind for 24 hours, measured from
  fetch time (`PhoneWeather`). An expired entry stays on disk until the app's cleanup
  removes it (`PhoneWeather.prune` and `LocalWeather.prune`, run at launch and whenever
  the app becomes active, in `MadeGoodApp.swift`) or iOS purges the cache. Apple says
  WeatherKit location "is used only to provide weather forecasts, is not associated with
  any personally identifiable information, and is never tracked between requests"
  ([WeatherKit](https://developer.apple.com/weatherkit/)). Not declared: the data goes
  to Apple.
- **Apple Maps** loads map images for the area on screen. Not declared, as above.
- **NOAA charts (#380), with Voyages (TestFlight builds since 1.1, item 12).** Charts download directly from
  NOAA, which sees your IP address and which region you download. Nothing is sent while
  you sail. With NOAA charts installed, the Charts screen asks NOAA for its list of every
  region at most once a day on Wi-Fi (Settings: Check for Updates). The request goes to
  NOAA, a third party, carries no identifier from the app, and never reaches the
  developer. Not declared; recheck this before submitting a build with Voyages for review.
- **Apple Health.** When Save to Health is on, the workout, its pause and resume events,
  route, heart rate and the recording UUID (as the HealthKit sync identifier) go to
  Apple Health on the user's devices. Not collected by MadeGood.
- **Files the user shares** (GPX, raw recordings, ZIP exports) go only where the user
  sends them. User-initiated sharing is not collection.
- **Crash reports and App Store analytics** that Apple shares with the developer when the
  user opts in are Apple's data. Not declared.

On the device only, and so not collected: the anchor alarm (`AnchorWatch`: the anchor
point, swing radius and fixes stay on the iPhone; AlarmKit schedules the alarms),
Session Debrief and Ask Your Logbook (#290; Apple's on-device model, no Private Cloud
Compute or network request, [session-debrief.md](session-debrief.md)), spoken cues,
Spotlight and Shortcuts indexing, and settings sync between the watch and iPhone over
WatchConnectivity.

Both privacy manifests declare tracking off and no collected data types
(`PrivacyManifestTests`).

**Device sync** (#340, #342, docs/PLAN.md §7): when the user turns it on, sealed
records go to the user's own private iCloud database or straight to the user's other
devices. The developer cannot read them (end-to-end encrypted, opaque names) and has no
access to a user's private CloudKit database, so they are not collected. `/privacy`
describes both transports.

**The website** (madegood.app) is static: no cookies or forms, and one script, which
counts visits as daily totals ([site.md](site.md)). Cloudflare serves it and keeps sampled security records, as
`/privacy` says. It is not part of the app, so it does not change the label.

## HealthKit

Entitlement: `com.apple.developer.healthkit` on the iPhone and watch apps (no clinical
records, no background delivery).

| | Types |
|---|---|
| Write (share) | Workouts (`HKWorkoutType`), workout routes (`HKSeriesType.workoutRoute()`). Heart rate and energy are added by `HKLiveWorkoutBuilder` during the workout |
| Read | Heart rate |

Draft justification for App Review:

> MadeGood records watersports sessions (sailing, windsurfing, kayak, canoe, SUP,
> motorboating). On Apple Watch and iPhone it runs an `HKWorkoutSession` so recording
> continues with the screen off, reads heart rate during the session to show it live
> with the current heart-rate zone and in the session summary (time in each zone),
> and, if the user keeps "Save to Health" on for that
> sport, saves the session to Health as a workout with manual pause and resume
> events and a route that leaves out positions from manual and automatic pauses.
> The recording UUID
> identifies the workout for HealthKit sync. A mirrored recording is saved by the
> Apple Watch. Motorboating is not
> saved to Health unless the user turns it on. Health data is not used for advertising
> and is not shared with third parties. Heart rate stays on the user's devices and is
> deleted with the session; MadeGood has no server to send it to.

Heart-rate zones (#97) add no HealthKit types. Zones come from the heart-rate samples
the session already records and a maximum heart rate the user sets in the app (190 bpm
to start); the app does not read age, date of birth or resting heart rate from Health.
Checked against `WorkoutSource.requestAuthorization`: share workouts and workout routes,
read heart rate, nothing else.

Purpose strings (items 6 and 9, in `apps/apple/Project.swift`):

- `NSHealthShareUsageDescription`: "MadeGood reads your heart rate during a session to
  show it live, with your heart-rate zone, and in your session summary."
- `NSHealthUpdateUsageDescription`: "MadeGood saves your sessions to Health as
  workouts, with the route and heart rate, for sports with Save to Health on."

## Background location

The iPhone app declares `UIBackgroundModes: location` and asks only for **When In Use**
authorization (`NSLocationWhenInUseUsageDescription`); nothing requests Always. Each
background use is started by the user and holds a `CLBackgroundActivitySession`, so iOS
shows the background location indicator throughout:

- **A recording** (`SessionRecorder`), from Start to Stop. One cut short by a crash is taken
  back at launch if HealthKit still runs its workout.
- **A voyage leg** (`VoyageRecorder`), from its start (by hand, or by itself when auto
  departure is on) to its end, with low-power location while moored between legs
  ([voyage-recording.md](voyage-recording.md)). A leg cut short by a relaunch resumes at
  launch. Voyages are in Release builds since TestFlight 1.1 (item 12).
- **The anchor alarm** (`AnchorWatch`), only while armed. It runs standard updates
  through `CLLocationManager` with `allowsBackgroundLocationUpdates` and
  `pausesLocationUpdatesAutomatically = false`, so fixes keep arriving while the boat
  lies still. Setup is foreground only, but it does use location: opening the Anchor
  Alarm screen (`AnchorWatch.beginSetup`) asks for When In Use permission if needed and
  starts foreground updates before anything is armed, to show the position and place the
  anchor point. Disarm invalidates the background session.
- **Man-overboard without a recording** (`ManOverboard`), while any mark still needs
  guidance or a press is waiting for its first fix, so a mark made during a countdown,
  a mirrored watch session or with nothing running keeps getting fixes when the phone
  locks. Clear removes only the current target; the next newest mark becomes the
  target, and background updates continue until the last mark is cleared. During a
  recording, MOB uses the recording's fixes.

Start-line pings during a countdown (`StartLineController`) and local conditions use
foreground location only (`CLServiceSession`, no background session). The watch app
uses `workout-processing` during its workout session.

Draft justification for App Review

> MadeGood records a GPS track of a session on the water. Users put the iPhone in a dry
> bag, a pocket or a mount and turn the screen off, often for hours during a motorboat
> trip, a sailing race or a long paddle. Recording must continue in the background for
> the track, distance and speed to be correct. The user explicitly starts and stops
> recording. MadeGood uses When In Use permission and the system shows the location
> indicator throughout. On Apple Watch, recording runs inside a HealthKit workout session.
> Motorboat sessions are usually recorded on the iPhone alone, without a watch.
>
> On iPhone, Record → Anchor alarm lets a boat operator explicitly arm a drift
> warning at a chosen point and swing radius. The alarm is a supplementary boating
> safety aid. It needs precise location while the screen is locked because the
> boat may remain at anchor for hours and start to drift at any time. The iPhone
> evaluates drift locally and uses the user's Alarms permission to sound a system
> alarm on the Lock Screen. MadeGood uses When In Use location authorization and
> shows the background location indicator while monitoring. Disarm ends background
> location for the alarm and removes the stored anchor point. Checking the boat
> remains the operator's responsibility.
>
> Man-overboard marks a position with a touch and hold and then guides the user back
> to it with distance and bearing. If no recording is running, MadeGood keeps
> receiving location in the background until every mark is cleared, because the phone
> may be locked or pocketed during a recovery.

The drift detector needs a running app and usable GPS fixes: a fix counts only with a
reported accuracy of 25 m or better (`AnchorAlarm.maximumAccuracy`). A fix is outside
when its distance from the anchor, less the larger of its accuracy and 5 m, still
exceeds the radius, so the alarm needs the boat more than 5 m beyond the circle;
three such fixes confirm drift (`confirmationFixCount`). Uncertain fixes leave the
count as it is; only a confidently inside fix resets it. With a 10 m radius and
fixes at the 25 m limit, a fix counts as outside only beyond 35 m from the anchor. A pending GPS backup alarm ("Check anchor and GPS") asks
the operator to check the anchor and GPS if usable fixes near the swing circle stop
arriving for about two minutes (`AnchorGPSLoss.timeout`, renewed at most every 30 s).
It can fire while GPS still delivers updates, if those updates are too inaccurate to
use. Force-quitting stops drift monitoring until
the app is reopened. The pending GPS backup alarm can still sound. The user
controls the Alarms permission in Settings. Turning it off also disables Lock Screen
sound for subsequent warnings.

**AlarmKit.** The iPhone app has `NSAlarmKitUsageDescription` and asks for the Alarms
permission (`AlarmManager.requestAuthorization`) only when the user taps Arm anchor
alarm for the first time; it is not requested at launch. It schedules two kinds of
system alarm, both only while the anchor alarm is armed: the drift alarm, when three
confident fixes fall more than 5 m outside the swing radius with no confidently inside
fix between them, and the GPS
backup alarm, renewed while usable fixes near the circle arrive and left to sound about
two minutes after they stop. Stop on a sounding drift alarm snoozes it for two minutes
(`AnchorAlarm.snoozeDuration`) while the boat stays outside. Disarm cancels both. No other feature uses AlarmKit.

### Purpose strings

Checked against the code for this draft (items 6 and 9). They describe the Release
build, which has Voyages since TestFlight 1.1 (item 12). The iPhone and watch share
the Health strings; each app has its own location and motion string. The iPhone app's
Local Network and camera strings are for nearby device sync and QR pairing
([device-sync.md](device-sync.md#nearby-devices)) and for boat instruments
([instruments.md](instruments.md)); the watch has neither. The iPhone's microphone and
speech-recognition strings are for spoken voyage log entries ([voyage-log.md](voyage-log.md)).
No Always, Bluetooth, photos, contacts or tracking string is needed: nothing uses those
APIs.

| Key | App | String |
|---|---|---|
| `NSLocationWhenInUseUsageDescription` | iPhone | "MadeGood records your track, speed and course during a session or a voyage, including with the screen off. It also uses your position for start-line pings, to mark a man-overboard position and guide you back to it, to follow a route you planned, to set an anchor point and watch for drift while the anchor alarm is armed, and, rounded to about 11 km, for local conditions if you turn them on." |
| `NSLocationWhenInUseUsageDescription` | Watch | "MadeGood records your track, speed and course during a session, including with the screen off. It also uses your position for start-line pings, and to mark a man-overboard position and guide you back to it." |
| `NSAlarmKitUsageDescription` | iPhone | "MadeGood sounds an alarm if your boat drifts outside the swing radius you set, or if usable GPS positions stop arriving while the anchor alarm is armed." |
| `NSMotionUsageDescription` | iPhone | "MadeGood records motion during a session to count paddle strokes, and reads air pressure during a voyage for the log’s barometer. The samples stay on your devices." Motion is recorded at 50 Hz in every sport and used live for strokes in kayak, canoe and SUP; the barometer (`CMAltimeter`) runs only during a voyage leg. |
| `NSMotionUsageDescription` | Watch | "MadeGood records motion during a session to count paddle strokes. The samples stay in the recording on your devices." |
| `NSLocalNetworkUsageDescription` | iPhone | "MadeGood connects to your boat’s instruments on the same Wi-Fi, if you set them up in Voyages, and finds your other iPhones on it to sync your sessions directly with them, if you turn on Nearby Devices. Only devices with your sync key can sync, and everything synced is encrypted." Asked when Nearby Devices is first turned on, when pairing, or on the first instrument connection. `NSBonjourServices` lists `_madegood-sync._tcp` and `_madegood-pair._tcp`. |
| `NSMicrophoneUsageDescription` | iPhone | "MadeGood listens only while you hold the button to speak a voyage log entry, and turns it into text on this iPhone. The audio isn’t saved or sent anywhere." Asked the first time Hold to Speak is held. |
| `NSSpeechRecognitionUsageDescription` | iPhone | "MadeGood transcribes spoken voyage log entries on this iPhone, without sending audio to a server. The transcript is saved with the log entry." |
| `NSCameraUsageDescription` | iPhone | "MadeGood uses the camera only to scan the pairing code your other iPhone shows, to sync with it. Nothing is recorded." Asked only by Join with a QR Code. |
| `NSHealthShareUsageDescription` | Both | See [HealthKit](#healthkit). |
| `NSHealthUpdateUsageDescription` | Both | See [HealthKit](#healthkit). |

Microphone audio and speech transcripts stay on the device, so neither changes the
privacy label.

## Background audio

The iPhone app also declares `UIBackgroundModes: audio`, only for spoken cues
(docs/metrics.md, "Start countdown and distance alerts"): an opt-in, per-sport setting
(off by default) that speaks distance, speed and the sport's headline values on laps,
distance alerts or a timer during a recording the user started, usually with the phone
locked in a pocket or dry bag. MadeGood plays no other audio, records none (no
microphone, so no new purpose string) and holds the audio session only while a cue
speaks: each cue activates it, speaks with `AVSpeechSynthesizer` and deactivates it so
other audio returns to full volume. The watch speaks inside its workout session
(`workout-processing`) and needs no extra mode. Speech is synthesized on the device and
nothing is sent anywhere, so the privacy label does not change.

Draft justification for App Review

> Spoken cues are an optional workout feature, like a running app's voice feedback.
> When a user turns them on for a sport, MadeGood speaks their distance and speed on
> each lap, at each distance alert or every few minutes while a recording they started
> runs with the screen locked. Background audio is used only to speak those cues during
> a recording.

## Account and deletion

- MadeGood has no accounts and no sign-in (#336), so Guideline 5.1.1(v)'s account
  deletion requirement does not apply. Everything works offline.
- **Deleting data:** delete a session in the iPhone app; it stays in Recently Deleted
  for 30 days, then is removed. Deleting the app removes everything it stored on that
  device. Workouts saved to Apple Health stay until the user deletes them in Health.
- Earlier TestFlight builds had an optional account on a MadeGood server. `/privacy` and
  `/support` tell those testers to email support to have uploaded data deleted; retiring
  that server is a separate maintainer step (docs/site.md).

## Export

- **Per session (iPhone):** session detail → Export GPX (GPX 1.1 track), and Share raw
  recording (the raw NDJSON folder, zipped: always raw format 2 and only the recording's
  own files; an older recording is converted, #87). The detail screen warns that exports
  contain precise locations and times.
- **Apple Health:** saved workouts and routes are exportable through Health.
- **Files app:** recordings live in the app's Documents folder, visible in Files
  (`UIFileSharingEnabled`).
- **All recordings (iPhone):** Settings → Your Data → Export All Recordings zips every
  recording on the phone, one folder each, exactly as Share raw recording sends it: raw
  format 2 (an older recording is converted through the same streaming converter and
  cache) and only the recording's own files, never an interrupted transfer's staging copy
  or the derived track. So no device-uptime reading leaves the phone, which the 8FFB.1
  boot-time declaration relies on. A folder that is not a readable recording is left out
  and counted in a message; a storage error fails the export instead. It then opens the
  share sheet. Export files are deleted when
  the share sheet finishes, and any left over are deleted at launch.

## Review notes (draft)

Paste the quoted block into App Store Connect → App Review Information → Notes. It
describes a Release archive without Voyages; add them before submitting a build that has
them (item 12).
Attach the screen recording of a real session (item 14). App Store Connect allows 4,000 bytes;
as plain text (bold markers removed, one line per paragraph) the note is 3,475 UTF-8
bytes.

> MadeGood records sailing, windsurfing, kayak, canoe, SUP and motorboat sessions on
> iPhone and Apple Watch. It is not for navigation, and its speeds are personal
> records, not certified measurements. There is no account or sign-in, and no MadeGood
> server: sessions stay on the device unless the user exports them.
>
> **Recording on land.** On iPhone, open Record, tap any sport and allow location.
> Walk or drive: speed, distance and the map update from GPS. Tap Stop, then open the
> session in History for the map, charts, laps, splits and replay. Sport metrics such
> as tacks, planing time or paddle strokes need real time on the water; the attached
> screen recording of a real session shows them.
>
> **Start line.** In Settings, open Sailing and set Countdown to 1 min. On the Record
> tab, tap Sailing to start the countdown. Tap one ping button, walk at least 15 m (the
> line must be at least 10 m long), then tap the other. Each ping needs a GPS fix
> accurate to 15 m, so do this outdoors with a clear sky. Distance to the line appears
> under the countdown once both ends are set. Time to burn and line bias need a real
> start (approaching the line from the pre-start side, and wind from sailing both
> tacks); the screen recording shows them.
>
> **Man-overboard.** On iPhone, the MOB button shows during sailing and motorboating
> sessions and their countdowns (tap Sailing on the Record tab). To show it on the
> start screen and for every sport, or to hide it, use Settings → Safety → Show Man
> Overboard (MOB) Button. Touch and hold MOB for about half a second to mark, so a stray
> tap can't set it. On Apple Watch, MOB is always on the session's controls page, next
> to Pause, and marks with a single tap. The man-overboard screen shows distance and
> bearing back to the mark. Clear removes the current mark. If you made more than one, the next newest becomes the
> target, and location keeps running until the last one is cleared.
>
> **Anchor alarm (iPhone).** On the Record tab, tap Anchor alarm below the sport list
> (also on a live motorboat session). Opening it starts location; allow it, with Precise
> Location on. The anchor point is already your current position (tap the map to move
> it; Use current position then moves it back). Choose the smallest swing radius
> (10 m) and tap Arm anchor alarm, then allow Alarms. Lock the phone and walk at least
> 70 m away (60 m beyond the circle), outdoors, and wait. Drift needs three fixes, each
> accurate to 25 m, that put the phone more than the larger of its accuracy and 5 m
> beyond the circle; then a system alarm sounds on the Lock Screen. Stop silences it for
> two minutes; it sounds again if you are still outside. Disarm ends monitoring. If no
> usable fix arrives for about two minutes while armed (GPS stops, or its fixes are too
> inaccurate, even if updates continue), a GPS backup alarm, "Check anchor and GPS",
> sounds instead.
>
> **Why location runs in the background for hours.** Recording keeps running with the
> screen off because the phone is in a dry bag or pocket for the whole session. The
> anchor alarm is a boating safety aid: a boat can lie at anchor for hours, often
> overnight, and start to drag at any time, so drift has to be checked while the phone
> is locked. Man-overboard keeps receiving location until every mark is cleared. Each
> is started by the user, uses When In Use permission, shows the location indicator,
> and stops on Stop, Disarm or Clear. AlarmKit is used only by the anchor alarm, to
> sound the drift and GPS backup alarms on the Lock Screen.


Not in the note, for the owner:

- The synthetic demo modes (`-demoSession`, `-demoOCS`, `-demoOffWater`) are Debug-only
  launch arguments (`DemoFeed.isEnabled` is `false` in Release), so App Review cannot
  use them. They are fine for screenshots, but the App Review attachment should be a
  screen recording of a real session on the Release build (item 14): tacks, a start
  with time to burn and line bias, planing or strokes.
- Time to burn shows only while the boat is on the pre-start side (right of the line
  looking from the pin to the boat end), moving at 0.3 m/s or more with a course that
  closes on the line, and within an hour of it (`StartLinePosition.timeToLine`). Line
  bias needs a pre-start wind estimate. Neither is reliable on land, so the walkthrough
  leaves them to the recording.
- The anchor walk: with a 10 m radius a fix counts as outside only beyond 10 m plus the
  larger of its accuracy and 5 m, so up to 35 m at the 25 m accuracy limit; 70 m leaves
  room for GPS error. The anchor point is fixed at the position when Arm is tapped
  unless the map was tapped, so arm where you start the walk.
- Steps above match the UI at the time of writing (`AnchorAlarmView`, `ManOverboardViews`,
  `StartLinePanel`). Walk through them on the submitted build.

## Listing

Final copy for App Store Connect. Counts are characters as App Store Connect counts them
(Unicode characters, including spaces and punctuation), checked with Python's `len`.

| Field | Limit | Count | Text |
|---|---|---|---|
| Name | 30 | 30 | MadeGood: Sail & Kayak Tracker |
| Subtitle | 30 | 30 | Windsurf, SUP, Canoe & Boating |
| Promotional text | 170 | 138 | Record sailing, windsurfing, paddling and motorboat sessions on Apple Watch and iPhone. No account needed, and your sessions stay private. |
| Keywords | 100 | 98 | `paddle,paddleboard,dinghy,regatta,race,GPS,speed,speedsurf,anchor,motorboat,tack,gybe,VMG,nautical` |
| Support URL | — | — | https://madegood.app/support (item 11) |
| Marketing URL | — | — | https://madegood.app |
| Privacy Policy URL | — | — | https://madegood.app/privacy |
| What's New (first release) | 4,000 | 128 | First release on the App Store. Record sailing, windsurfing, kayak, canoe, SUP and motorboat sessions on Apple Watch and iPhone. |

- **Name:** kept from PLAN §1. The subtitle names the other four sports, and the
  keywords repeat no word from the name or subtitle, since App Store search already
  indexes those.
- **Keywords:** no spaces after commas, no plurals of indexed words, no competitor or
  trademark names. "paddle" and "paddleboard" cover canoe and SUP searches;
  "speedsurf", "tack", "gybe" and "VMG" are the metrics; "anchor" is the alarm.
- **What's New:** App Store Connect shows this field only from the second version, so
  it may not appear for the first release. Keep the text for the next release note if so.
- **Promotional text** can change without a new build, so it stays general; use it
  later for news.
- **Description:** 2,514 of 4,000 characters. It claims only what this build does,
  says "Not for navigation", says there is no account, and leaves out Voyages. It
  predates device sync, which this build has (item 20).

```text
MadeGood records your time on the water with Apple Watch, iPhone, or both. Start a session, put the phone in a dry bag or the watch on your wrist, and review your track, speed and sport-specific numbers afterwards. There is no account to create: sessions are recorded and stored on your devices.

SAILING
• Tacks and gybes, a wind direction estimate, and VMG upwind and downwind
• Start countdown with a start line: ping the pin and the boat end, then see distance to the line, time to burn, line bias and an OCS warning at the gun
• Compare a session's wind estimate with modeled wind from Apple Weather

WINDSURFING
• Speedsurfing bests: 2 s, 10 s, 5×10 s, 500 m, nautical mile and alpha 500
• Planing time against a threshold you set, and estimated gybes

KAYAK, CANOE AND SUP
• Stroke rate, stroke count and distance per stroke
• Stroke intervals of 100 strokes in replay, to compare one part of a paddle with another

MOTORBOATING
• Trip log in nautical miles, engine time and a fuel estimate
• Anchor alarm on iPhone: arm it at your anchor point with a swing radius, and the iPhone sounds a system alarm if the boat drifts outside it, or if usable GPS positions stop arriving

ON APPLE WATCH
• Start from your wrist and see live speed, distance and heart rate with your heart-rate zone
• Mark a man-overboard position and get a bearing and distance back to it
• Lock the screen against spray
• The watch records on its own and hands the session to your iPhone

ON IPHONE
• Record with the screen off, with a Live Activity on the Lock Screen
• Man-overboard: touch and hold to mark a position, then steer back with distance and bearing
• Optional local conditions on the start screen, from Apple Weather
• Review each session with a speed-colored map, charts, laps, 1 km splits, time in heart-rate zones and replay; trim the start or end
• Export any session as GPX

APPLE HEALTH
Save sessions to Apple Health as workouts with the route and heart rate. You choose per sport.

PRIVACY
No ads, no analytics, no tracking, no account. Your sessions stay on your devices unless you export them.

NOT FOR NAVIGATION
Maps, the start line, man-overboard and the anchor alarm are aids. They depend on GPS and on the app running, and they don't replace a lookout, charts or proper seamanship. Speeds are personal records, not certified measurements.

OPEN SOURCE
MadeGood is open source under Apache 2.0. The apps, the algorithms and the website are on GitHub.

Requires iOS 26. The Apple Watch app requires watchOS 26.
```

- **Category:** Sports (primary), Health & Fitness (secondary). Confirm.
- **Age rating:** 4+ (no objectionable content; no unrestricted web access; no
  user-to-user communication). Nothing a user writes is shown to anyone else. Confirm the user-generated content answer in the current
  questionnaire.
- **Export compliance:** `ITSAppUsesNonExemptEncryption = false` is set from when the
  app used HTTPS only. Device sync's own encryption reopens the answer (item 19).
- **Screenshots:** `scripts/app-store-screenshots` (after generating the Xcode project)
  runs the `PhoneAppStoreScreenshots` and `WatchAppStoreScreenshots` UI test classes on
  its own iPhone 18 Pro Max and Apple Watch Ultra 4 (49mm) simulators, with the status
  bar set to 9:41, full battery and signal, and light appearance (watchOS simulators
  allow no status bar override, so the watch clock shows the time of the run). It writes
  `build/app-store-screenshots/iphone-6.9/NN-name.png` at 1320 × 2868 (iPhone with
  Dynamic Island, large display) and `build/app-store-screenshots/watch-ultra/NN-name.png`
  at 422 × 514 (Apple Watch Ultra 4 and 3), and fails if a shot is missing, the wrong
  size or has an alpha channel. `--device iphone` or `--device watch` captures one set.
  The shots use the synthetic demo data (`-demoSession`, `-demoHistory`, canned weather),
  never a real session; the folder is gitignored, so upload the PNGs by hand. Check App
  Store Connect's current list of required sizes before submitting.
