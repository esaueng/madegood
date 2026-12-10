import Testing

@testable import WaterKit

@Suite struct SpokenCuesTests {
    // MARK: Settings

    @Test func offByDefaultForEverySport() {
        for sport in Sport.allCases {
            let cues = SportSettings.standard(for: sport).spokenCues
            #expect(cues == .off)
            #expect(!cues.isEnabled)
            #expect(cues.intervalSeconds == nil)
        }
    }

    /// Settings stored by a build before spoken cues have none of the new keys.
    @Test func oldSettingsReadAsOff() {
        let store = SportSettingsTests.Store()
        store.values[SportSettings.Key.distanceAlert(.kayak)] = 1.0
        store.values[SportSettings.Key.countdown(.kayak)] = 3
        let settings = SportSettings(sport: .kayak, reading: store.read)
        #expect(settings.spokenCues == .off)
        #expect(settings.distanceAlert == 1)
    }

    @Test func roundTripsAndStoresOnlyChanges() {
        let store = SportSettingsTests.Store()
        var settings = SportSettings.standard(for: .sup)
        settings.write(sport: .sup, to: store.write)
        for key in SpokenCueSettings.Key.all(.sup) { #expect(store.values[key] == nil) }

        settings.spokenCues = SpokenCueSettings(onLap: true, onDistanceAlert: true, everyMinutes: 10)
        settings.write(sport: .sup, to: store.write)
        #expect(SportSettings(sport: .sup, reading: store.read).spokenCues == settings.spokenCues)
        #expect(SportSettings(sport: .kayak, reading: store.read).spokenCues == .off)

        settings.spokenCues = .off
        settings.write(sport: .sup, to: store.write)
        for key in SpokenCueSettings.Key.all(.sup) { #expect(store.values[key] == nil) }
    }

    /// Launch arguments arrive as strings; out-of-range minutes are ignored.
    @Test func readsStringsAndRejectsBadMinutes() {
        let store = SportSettingsTests.Store()
        store.values[SpokenCueSettings.Key.onLap(.sailing)] = "YES"
        store.values[SpokenCueSettings.Key.everyMinutes(.sailing)] = "5"
        var cues = SpokenCueSettings(sport: .sailing, reading: store.read)
        #expect(cues.onLap)
        #expect(cues.everyMinutes == 5)
        #expect(cues.intervalSeconds == 300)

        store.values[SpokenCueSettings.Key.everyMinutes(.sailing)] = -3
        cues = SpokenCueSettings(sport: .sailing, reading: store.read)
        #expect(cues.everyMinutes == 0)
        store.values[SpokenCueSettings.Key.everyMinutes(.sailing)] = Double.infinity
        cues = SpokenCueSettings(sport: .sailing, reading: store.read)
        #expect(cues.everyMinutes == 0)
    }

    @Test func keysArePartOfTheSportsKeys() {
        for sport in Sport.allCases {
            for key in SpokenCueSettings.Key.all(sport) {
                #expect(SportSettings.Key.all(sport).contains(key))
            }
        }
        #expect(SettingsSync.storedKeys.contains(SpokenCueSettings.Key.everyMinutes(.motorboating)))
    }

    // MARK: Sync

    @Test func syncsBetweenDevicesIncludingTurningOff() {
        let phone = SettingsSyncTests.Device(id: "phone")
        let watch = SettingsSyncTests.Device(id: "watch")
        phone.edit(.kayak, at: 10) { $0.spokenCues.onLap = true }
        watch.edit(.kayak, at: 11) { $0.spokenCues.everyMinutes = 5 }
        _ = phone.receive(watch.snapshot)
        _ = watch.receive(phone.snapshot)
        let both = SpokenCueSettings(onLap: true, everyMinutes: 5)
        #expect(phone.settings(.kayak).spokenCues == both)
        #expect(watch.settings(.kayak).spokenCues == both)

        watch.edit(.kayak, at: 20) { $0.spokenCues.onLap = false }
        _ = phone.receive(watch.snapshot)
        #expect(phone.settings(.kayak).spokenCues == SpokenCueSettings(everyMinutes: 5))
        #expect(phone.snapshot[SpokenCueSettings.Key.onLap(.kayak)] == nil)
    }

    /// A snapshot from a build before spoken cues never carries their keys, so it cannot
    /// turn them off, even when it is newer.
    @Test func olderSnapshotKeepsSpokenCues() {
        let phone = SettingsSyncTests.Device(id: "phone")
        phone.edit(.sailing, at: 10) { $0.spokenCues.onDistanceAlert = true }
        let older = SettingsSyncTests.Device(id: "watch")
        older.edit(.sailing, at: 50) { $0.countdownMinutes = 5 }
        var snapshot = older.snapshot
        for key in SpokenCueSettings.Key.all(.sailing) { snapshot[key] = nil }
        var stamps = snapshot[SettingsSync.Key.stamps] as? [String: Any] ?? [:]
        for key in SpokenCueSettings.Key.all(.sailing) { stamps[key] = nil }
        snapshot[SettingsSync.Key.stamps] = stamps
        _ = phone.receive(snapshot)
        #expect(phone.settings(.sailing).countdownMinutes == 5)
        #expect(phone.settings(.sailing).spokenCues.onDistanceAlert)

        let legacy = SettingsSyncTests.LegacyBuild(id: "legacy")
        legacy.edit(SportSettings.Key.countdown(.sailing), 3, at: 100)
        _ = phone.receive(legacy.snapshot)
        #expect(phone.settings(.sailing).countdownMinutes == 3)
        #expect(phone.settings(.sailing).spokenCues.onDistanceAlert)
    }

    // MARK: Text

    @Test func paddlingSaysDistanceSpeedAndStrokeRate() {
        let text = SpokenCue.text(
            for: .distanceAlert(distance: 2000), sport: .kayak,
            values: SpokenCueValues(distance: 2003, speed: 7.4 / 3.6, strokeRate: 61.6),
            speedUnit: .kilometresPerHour, distanceUnit: .metric)
        #expect(text == "2 kilometres, 7.4 kilometres an hour, 62 strokes a minute")
    }

    @Test func lapAndTimedCuesLeadWithTheirTrigger() {
        let values = SpokenCueValues(distance: 850, speed: 2)
        #expect(
            SpokenCue.text(
                for: .lap(index: 2), sport: .sup, values: values, speedUnit: .kilometresPerHour,
                distanceUnit: .metric) == "Lap 2, 850 metres, 7.2 kilometres an hour")
        #expect(
            SpokenCue.text(
                for: .interval(elapsed: 3900), sport: .canoe, values: SpokenCueValues(distance: 1609.344),
                speedUnit: .milesPerHour, distanceUnit: .statuteMiles) == "1 hour 5 minutes, 1 mile")
    }

    @Test func sailingAddsVMGOnlyWithWind() {
        let knot = 1852.0 / 3600
        let values = SpokenCueValues(distance: 2315, speed: 6.25 * knot)
        #expect(
            SpokenCue.text(
                for: .interval(elapsed: 600), sport: .sailing, values: values, speedUnit: .knots,
                distanceUnit: .nauticalMiles) == "10 minutes, 1.25 nautical miles, 6.3 knots")
        var windy = values
        windy.vmg = 1 * knot
        #expect(
            SpokenCue.text(
                for: .interval(elapsed: 600), sport: .sailing, values: windy, speedUnit: .knots,
                distanceUnit: .nauticalMiles) == "10 minutes, 1.25 nautical miles, 6.3 knots, VMG 1 knot")
    }

    /// Design review CUE-13: a negative VMG (sailing away from the wind) was spoken from a
    /// hyphen, which some voices read as nothing, so it sounded positive.
    @Test func aNegativeVMGSaysMinus() {
        let knot = 1852.0 / 3600
        let values = SpokenCueValues(distance: 2037.2, speed: 5 * knot, vmg: -2.3 * knot)
        #expect(
            SpokenCue.text(
                for: .interval(elapsed: 600), sport: .sailing, values: values, speedUnit: .knots,
                distanceUnit: .nauticalMiles) == "10 minutes, 1.1 nautical miles, 5 knots, VMG minus 2.3 knots")
        #expect(SpokenCue.speed(-1 * knot, unit: .knots) == "minus 1 knot")
        // Rounds to zero: no "minus 0".
        #expect(SpokenCue.speed(-0.01 * knot, unit: .knots) == "0 knots")
    }

    @Test func aSampleCueIsInTheSportsUnits() {
        #expect(
            SpokenCue.sample(sport: .kayak, runCallouts: false, speedUnit: .kilometresPerHour, distanceUnit: .metric)
                == "Lap 1, 850 metres, 7.2 kilometres an hour, 60 strokes a minute")
        #expect(
            SpokenCue.sample(sport: .windsurfing, runCallouts: true, speedUnit: .knots, distanceUnit: .metric)
                == "Run 1, top 24.8 knots. Ten second best 23.1.")
        #expect(
            SpokenCue.sample(sport: .windsurfing, runCallouts: false, speedUnit: .knots, distanceUnit: .metric)
                == "Lap 1, 5 kilometres, 20 knots, ten second best 23.1")
        for sport in Sport.allCases {
            #expect(
                !SpokenCue.sample(sport: sport, runCallouts: true, speedUnit: .knots, distanceUnit: .nauticalMiles)
                    .isEmpty)
        }
    }

    @Test func windsurfAddsTheTenSecondBestAndMotorboatSaysTrip() {
        let knot = 1852.0 / 3600
        #expect(
            SpokenCue.text(
                for: .lap(index: 1), sport: .windsurfing,
                values: SpokenCueValues(distance: 1852, speed: 20 * knot, best10s: 28.44 * knot), speedUnit: .knots,
                distanceUnit: .nauticalMiles) == "Lap 1, 1 nautical mile, 20 knots, ten second best 28.4")
        // With no current speed, the 10 s best carries the unit itself.
        #expect(
            SpokenCue.text(
                for: .interval(elapsed: 900), sport: .windsurfing,
                values: SpokenCueValues(distance: 1852, best10s: 28.44 * knot), speedUnit: .kilometresPerHour,
                distanceUnit: .nauticalMiles) == "15 minutes, 1 nautical mile, ten second best 52.7 kilometres an hour")
        #expect(
            SpokenCue.text(
                for: .distanceAlert(distance: 9260), sport: .motorboating,
                values: SpokenCueValues(distance: 9300, speed: 15 * knot, strokeRate: 40, vmg: 3), speedUnit: .knots,
                distanceUnit: .nauticalMiles) == "trip 5 nautical miles, 15 knots")
    }

    @Test func missingValuesAreLeftOut() {
        #expect(
            SpokenCue.text(
                for: .lap(index: 0), sport: .kayak, values: SpokenCueValues(distance: 0), speedUnit: .metresPerSecond,
                distanceUnit: .metric) == "Lap 1, 0 metres")
        #expect(SpokenCue.speed(1, unit: .metresPerSecond) == "1 metre a second")
        #expect(SpokenCue.duration(7200) == "2 hours")
        #expect(SpokenCue.duration(59) == "1 minute")
    }

    // MARK: Timing

    @Test func timerFiresOncePerIntervalAndOnceAfterAGap() {
        #expect(SpokenCueTimer(interval: nil) == nil)
        #expect(SpokenCueTimer(interval: 0) == nil)
        var timer = SpokenCueTimer(interval: 300)!
        func update(elapsed: Double) -> Double? { timer.update(elapsed: elapsed) }
        #expect(update(elapsed: 299) == nil)
        #expect(update(elapsed: 300) == 300)
        #expect(update(elapsed: 301) == nil)
        #expect(update(elapsed: 1250) == 1200)  // suspended across three intervals
        #expect(update(elapsed: 1000) == nil)  // time never repeats a cue
        #expect(update(elapsed: .nan) == nil)
    }

    @Test func gateFollowsSettingsBlockersPauseAndGap() {
        var gate = SpokenCueGate(settings: SpokenCueSettings(onLap: true, everyMinutes: 5))
        func speak(
            _ trigger: SpokenCueTrigger, at now: Double, paused: Bool = false, blockers: SpokenCueBlockers = .none
        ) -> Bool {
            gate.shouldSpeak(trigger, at: now, paused: paused, blockers: blockers)
        }
        #expect(!speak(.distanceAlert(distance: 1000), at: 0))
        #expect(speak(.lap(index: 1), at: 100))
        #expect(!speak(.interval(elapsed: 300), at: 105))  // within the gap
        #expect(speak(.interval(elapsed: 300), at: 111))
        #expect(!speak(.interval(elapsed: 600), at: 600, paused: true))
        #expect(speak(.lap(index: 2), at: 620, paused: true))
        for blockers in [
            SpokenCueBlockers(countdown: true), SpokenCueBlockers(manOverboard: true),
            SpokenCueBlockers(anchorAlarm: true), SpokenCueBlockers(speakerUnavailable: true),
        ] {
            #expect(!speak(.lap(index: 3), at: 1000, blockers: blockers))
        }
        // A blocked cue is dropped, not counted as spoken.
        #expect(gate.lastSpokenAt == 620)
        #expect(speak(.lap(index: 3), at: 1000))
    }

    /// `maySpeak` checks without recording: a cue the speaker then drops (#268, a safety cue
    /// speaking) starts no gap, and only `recordSpoken` does.
    @Test func maySpeakDoesNotRecord() {
        var gate = SpokenCueGate(settings: SpokenCueSettings(onLap: true))
        #expect(gate.maySpeak(.lap(index: 1), at: 100))
        #expect(gate.lastSpokenAt == nil)
        #expect(gate.maySpeak(.lap(index: 2), at: 106))
        gate.recordSpoken(at: 106)
        #expect(gate.lastSpokenAt == 106)
        #expect(!gate.maySpeak(.lap(index: 3), at: 110))
        #expect(gate.maySpeak(.lap(index: 3), at: 116))
        #expect(!gate.maySpeak(.lap(index: 3), at: 120, blockers: SpokenCueBlockers(countdown: true)))
    }
}
