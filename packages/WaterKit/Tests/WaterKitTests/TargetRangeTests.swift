import Testing

@testable import WaterKit

/// Paddling target ranges (#250): the evaluator's hold, hysteresis, settle and pause rules,
/// and the settings that hold the ranges.
@Suite struct TargetRangeTests {
    let range = TargetRange(lower: 58, upper: 64)
    let config = TargetRangeMonitor.Config(hold: 5, settle: 10, margin: 1)

    /// Feeds one value a second from `from` through `to` and returns the cues by time.
    func run(
        _ monitor: inout TargetRangeMonitor, from: Int, to: Int, active: Bool = true, value: (Int) -> Double?
    ) -> [Int: TargetCue] {
        var cues: [Int: TargetCue] = [:]
        for t in from...to {
            if let cue = monitor.update(value: value(t), at: Double(t), active: active) { cues[t] = cue }
        }
        return cues
    }

    @Test func zoneCountsTheBoundsAsInRange() {
        #expect(range.zone(of: 58) == .inRange)
        #expect(range.zone(of: 64) == .inRange)
        #expect(range.zone(of: 57.9) == .low)
        #expect(range.zone(of: 64.1) == .high)
        #expect(!TargetRange(lower: 60, upper: 60).isValid)
        #expect(!TargetRange(lower: 0, upper: 60).isValid)
        #expect(!TargetRange(lower: 50, upper: .infinity).isValid)
    }

    @Test func noZoneOrCueBeforeTheRateSettles() {
        var monitor = TargetRangeMonitor(range: range, config: config)
        // Out of range from the first reading: nothing until settle (10 s) plus hold (5 s).
        let cues = run(&monitor, from: 0, to: 14) { _ in 50 }
        #expect(cues.isEmpty)
        #expect(monitor.zone == nil)
        #expect(monitor.update(value: 50, at: 15, active: true) == .low)
        #expect(monitor.zone == .low)
    }

    @Test func startingInRangeIsSilent() {
        var monitor = TargetRangeMonitor(range: range, config: config)
        let cues = run(&monitor, from: 0, to: 30) { _ in 61 }
        #expect(cues.isEmpty)
        #expect(monitor.zone == .inRange)
    }

    @Test func leavingNeedsTheFullHold() {
        var monitor = TargetRangeMonitor(range: range, config: config)
        _ = run(&monitor, from: 0, to: 20) { _ in 61 }
        // Four seconds high, then back: no cue.
        var cues = run(&monitor, from: 21, to: 24) { _ in 70 }
        cues.merge(run(&monitor, from: 25, to: 40) { _ in 61 }) { a, _ in a }
        #expect(cues.isEmpty)
        // Five seconds high: one cue, at the end of the hold.
        cues = run(&monitor, from: 41, to: 60) { _ in 70 }
        #expect(cues == [46: .high])
        #expect(monitor.zone == .high)
    }

    @Test func lowAndHighAreDistinctAndReturnIsSoft() {
        var monitor = TargetRangeMonitor(range: range, config: config)
        _ = run(&monitor, from: 0, to: 20) { _ in 61 }
        let cues = run(&monitor, from: 21, to: 80) { t in
            switch t {
            case ..<40: 55
            case ..<60: 61
            default: 68
            }
        }
        #expect(cues == [26: .low, 45: .backInRange, 65: .high])
    }

    @Test func hysteresisHoldsOffChatterAtTheBound() {
        var monitor = TargetRangeMonitor(range: range, config: config)
        _ = run(&monitor, from: 0, to: 20) { _ in 61 }
        #expect(run(&monitor, from: 21, to: 30) { _ in 57 } == [26: .low])
        // Hovering just inside the lower bound (within the 1 spm margin) is still low.
        #expect(run(&monitor, from: 31, to: 60) { t in t.isMultiple(of: 2) ? 58.5 : 57.5 }.isEmpty)
        #expect(monitor.zone == .low)
        // Past the margin it comes back.
        #expect(run(&monitor, from: 61, to: 70) { _ in 59.5 } == [66: .backInRange])
    }

    @Test func marginIsCappedForNarrowRanges() {
        let narrow = TargetRange(lower: 2.7, upper: 2.8)
        var monitor = TargetRangeMonitor(range: narrow, config: .init(hold: 5, settle: 10, margin: 0.5))
        _ = run(&monitor, from: 0, to: 20) { _ in 2.5 }
        #expect(monitor.zone == .low)
        // A margin of a quarter of the width (0.025 m/s), not 0.5: the middle counts.
        #expect(run(&monitor, from: 21, to: 30) { _ in 2.75 } == [26: .backInRange])
    }

    @Test func pausesAndGapsSilenceAndResettle() {
        var monitor = TargetRangeMonitor(range: range, config: config)
        _ = run(&monitor, from: 0, to: 20) { _ in 61 }
        // Auto-paused while the rate is low: no zone, no cue.
        #expect(run(&monitor, from: 21, to: 40, active: false) { _ in 40 }.isEmpty)
        #expect(monitor.zone == nil)
        // On resume the rate settles again before it is judged.
        let cues = run(&monitor, from: 41, to: 60) { _ in 50 }
        #expect(cues == [56: .low])

        // A blank rate (paddling stopped) is a gap; coming back in the same zone is silent.
        #expect(run(&monitor, from: 61, to: 63) { _ in nil }.isEmpty)
        #expect(monitor.zone == nil)
        #expect(run(&monitor, from: 64, to: 90) { _ in 50 }.isEmpty)
        #expect(monitor.zone == .low)
        // Coming back in a different zone cues the change.
        _ = run(&monitor, from: 91, to: 92) { _ in nil }
        #expect(run(&monitor, from: 93, to: 120) { _ in 61 } == [108: .backInRange])
    }

    @Test func invalidRangeNeverCues() {
        var monitor = TargetRangeMonitor(range: TargetRange(lower: 64, upper: 58), config: config)
        #expect(run(&monitor, from: 0, to: 60) { _ in 40 }.isEmpty)
        #expect(monitor.zone == nil)
    }

    // MARK: Settings

    @Test func targetsAreOffByDefaultAndRoundTrip() {
        let store = SportSettingsTests.Store()
        for sport in Sport.allCases {
            #expect(SportSettings.standard(for: sport).targetStrokeRate == nil)
            #expect(SportSettings.standard(for: sport).targetSpeed == nil)
        }
        var settings = SportSettings.standard(for: .kayak)
        settings.targetStrokeRate = TargetRange(lower: 58, upper: 64)
        settings.targetSpeed = TargetRange(lower: 2.2, upper: 2.6)
        settings.write(sport: .kayak, to: store.write)
        #expect(SportSettings(sport: .kayak, reading: store.read) == settings)

        // Off again removes every key.
        settings.targetStrokeRate = nil
        settings.targetSpeed = nil
        settings.write(sport: .kayak, to: store.write)
        #expect(store.values.compactMapValues { $0 }.isEmpty)
    }

    @Test func targetsArePaddlingOnly() {
        let store = SportSettingsTests.Store()
        var settings = SportSettings.standard(for: .sailing)
        settings.targetStrokeRate = TargetRange(lower: 58, upper: 64)
        settings.write(sport: .sailing, to: store.write)
        #expect(store.values.compactMapValues { $0 }.isEmpty)
        #expect(!SportSettings.Key.all(.sailing).contains(SportSettings.Key.targetStrokeRate(.sailing)))
        #expect(SportSettings.Key.all(.sup).contains(SportSettings.Key.targetSpeed(.sup)))
    }

    @Test func readsTargetsTolerantly() {
        let store = SportSettingsTests.Store()
        typealias K = SportSettings.Key
        // Launch arguments arrive as strings, as stored values do.
        store.values[K.targetStrokeRate(.canoe)] = "58,64"
        // Malformed, reversed, out-of-limits or non-string values are off.
        store.values[K.targetSpeed(.canoe)] = "2.0"
        store.values[K.targetStrokeRate(.sup)] = "70,60"
        store.values[K.targetSpeed(.sup)] = 2.0
        store.values[K.targetSpeed(.kayak)] = "2,90"
        store.values[K.targetStrokeRate(.kayak)] = "a,b"
        #expect(SportSettings(sport: .canoe, reading: store.read).targetStrokeRate == TargetRange(lower: 58, upper: 64))
        #expect(SportSettings(sport: .canoe, reading: store.read).targetSpeed == nil)
        #expect(SportSettings(sport: .sup, reading: store.read) == .standard(for: .sup))
        #expect(SportSettings(sport: .kayak, reading: store.read) == .standard(for: .kayak))
    }

    @Test func storedSpeedReadsBackExactly() {
        let store = SportSettingsTests.Store()
        var settings = SportSettings.standard(for: .sup)
        settings.targetSpeed = TargetRange(lower: SpeedUnit.knots.toSI(3.5), upper: SpeedUnit.milesPerHour.toSI(5.5))
        settings.write(sport: .sup, to: store.write)
        #expect(SportSettings(sport: .sup, reading: store.read).targetSpeed == settings.targetSpeed)
    }

    @Test func speedChoicesFollowTheDisplayUnit() {
        let kmh = SportSettings.defaultTargetSpeed(in: .kilometresPerHour)
        #expect(abs(SpeedUnit.kilometresPerHour.fromSI(kmh.lower) - 7) < 1e-9)
        #expect(abs(SpeedUnit.kilometresPerHour.fromSI(kmh.upper) - 9) < 1e-9)
        for unit in SpeedUnit.allCases {
            let range = SportSettings.defaultTargetSpeed(in: unit)
            #expect(range.isValid)
            let choices = SportSettings.targetSpeedChoices(in: unit)
            #expect(choices.contains(SportSettings.nearestTargetSpeedChoice(range.lower, in: unit)))
        }
        // A target set in km/h shows as the nearest knot choice after a unit change.
        #expect(SportSettings.nearestTargetSpeedChoice(SpeedUnit.kilometresPerHour.toSI(8), in: .knots) == 4.5)
    }

    @Test func targetsSyncByKey() {
        let phone = SettingsSyncTests.Device(id: "phone")
        let watch = SettingsSyncTests.Device(id: "watch")
        phone.edit(.kayak, at: 10) { $0.targetStrokeRate = TargetRange(lower: 58, upper: 64) }
        watch.edit(.kayak, at: 11) { $0.targetSpeed = TargetRange(lower: 2, upper: 2.5) }
        _ = watch.receive(phone.snapshot)
        _ = phone.receive(watch.snapshot)
        #expect(watch.settings(.kayak) == phone.settings(.kayak))
        #expect(watch.settings(.kayak).targetStrokeRate == TargetRange(lower: 58, upper: 64))
        #expect(phone.settings(.kayak).targetSpeed == TargetRange(lower: 2, upper: 2.5))

        // Turning a target off propagates.
        watch.edit(.kayak, at: 20) { $0.targetStrokeRate = nil }
        _ = phone.receive(watch.snapshot)
        #expect(phone.settings(.kayak).targetStrokeRate == nil)
    }

    // MARK: Review findings (PR #269)

    /// Review finding 1: crossing edits of the two bounds on two devices (Low 63 on one,
    /// High 60 on the other) used to merge into 63–60, read as off, and a later save then
    /// deleted both bounds everywhere. A range is now one setting: the newer edit wins it whole.
    @Test func crossingBoundEditsKeepTheNewerWholeRange() {
        let phone = SettingsSyncTests.Device(id: "phone")
        let watch = SettingsSyncTests.Device(id: "watch")
        phone.edit(.kayak, at: 10) { $0.targetStrokeRate = TargetRange(lower: 55, upper: 65) }
        _ = watch.receive(phone.snapshot)
        phone.edit(.kayak, at: 20) { $0.targetStrokeRate?.lower = 63 }
        watch.edit(.kayak, at: 21) { $0.targetStrokeRate?.upper = 60 }
        _ = watch.receive(phone.snapshot)
        _ = phone.receive(watch.snapshot)
        #expect(phone.settings(.kayak).targetStrokeRate == TargetRange(lower: 55, upper: 60))
        #expect(watch.settings(.kayak) == phone.settings(.kayak))

        // A later unrelated save keeps the range.
        phone.edit(.kayak, at: 30) { $0.countdownMinutes = 1 }
        _ = watch.receive(phone.snapshot)
        #expect(watch.settings(.kayak).targetStrokeRate == TargetRange(lower: 55, upper: 60))
    }

    /// A stamped build from before targets: its apply only takes the keys it knows (values
    /// and stamps), so a snapshot reaches its store without the target keys.
    static func asSeenByAPreTargetBuild(_ snapshot: [String: Any]) -> [String: Any] {
        let targets = Set(Sport.allCases.flatMap(SportSettings.Key.targets))
        var result = snapshot.filter { !targets.contains($0.key) }
        var stamps = snapshot[SettingsSync.Key.stamps] as? [String: Any] ?? [:]
        for key in targets { stamps[key] = nil }
        result[SettingsSync.Key.stamps] = stamps
        return result
    }

    /// Review finding 2 (does not reproduce): an older stamped build never holds a stamp for
    /// a target key, because `SettingsSync.apply` and `save` only stamp keys the build knows,
    /// so its snapshots never carry a target stamp without the value, and never delete one.
    @Test func olderStampedBuildNeverDeletesANewerTarget() {
        let watch = SettingsSyncTests.Device(id: "watch")
        let older = SettingsSyncTests.Device(id: "phone")
        watch.edit(.kayak, at: 10) { $0.targetStrokeRate = TargetRange(lower: 55, upper: 65) }
        _ = older.receive(Self.asSeenByAPreTargetBuild(watch.snapshot))
        watch.edit(.kayak, at: 20) { $0.targetStrokeRate?.lower = 58 }
        _ = older.receive(Self.asSeenByAPreTargetBuild(watch.snapshot))
        older.edit(.kayak, at: 30) { $0.countdownMinutes = 3 }
        let sent = older.snapshot
        let stamps = sent[SettingsSync.Key.stamps] as? [String: Any] ?? [:]
        #expect(Set(stamps.keys).isDisjoint(with: SportSettings.Key.targets(.kayak)))
        _ = watch.receive(sent)
        #expect(watch.settings(.kayak).targetStrokeRate == TargetRange(lower: 58, upper: 65))
        #expect(watch.settings(.kayak).countdownMinutes == 3)
    }

    /// The same for a build from before per-setting versions.
    @Test func legacyBuildNeverDeletesATarget() {
        let watch = SettingsSyncTests.Device(id: "watch")
        let legacy = SettingsSyncTests.LegacyBuild(id: "legacy")
        watch.edit(.kayak, at: 10) { $0.targetStrokeRate = TargetRange(lower: 55, upper: 65) }
        legacy.receive(watch.snapshot)
        legacy.edit(SportSettings.Key.countdown(.kayak), 3, at: 100)
        _ = watch.receive(legacy.snapshot)
        #expect(watch.settings(.kayak).targetStrokeRate == TargetRange(lower: 55, upper: 65))
        #expect(watch.settings(.kayak).countdownMinutes == 3)
    }

    /// Review finding 4: a 0.5–0.6 m/s range seen in knots put both bounds on the 1 kn step,
    /// leaving the Low picker empty and the High picker without its selection.
    @Test func pickersAlwaysHoldTheirOwnValue() {
        for unit in SpeedUnit.allCases {
            for range in [TargetRange(lower: 0.5, upper: 0.6), TargetRange(lower: 2.01, upper: 2.02),
                          TargetRange(lower: 14, upper: 15)] {
                let grid = SportSettings.targetSpeedChoices(in: unit)
                let lower = unit.fromSI(range.lower)
                let upper = unit.fromSI(range.upper)
                let lows = TargetRange.pickerChoices(grid: grid, lower: lower, upper: upper, for: .lower)
                let highs = TargetRange.pickerChoices(grid: grid, lower: lower, upper: upper, for: .upper)
                #expect(lows.contains(lower), "\(unit) \(range)")
                #expect(highs.contains(upper), "\(unit) \(range)")
                #expect(lows.allSatisfy { $0 < upper } && highs.allSatisfy { $0 > lower })
                #expect(lows == lows.sorted() && Set(lows).count == lows.count)
                // The selection converts back to the stored value: viewing changes nothing.
                #expect(abs(unit.toSI(lower) - range.lower) < 1e-12)
            }
        }
        // Stroke rate off the whole-number grid (set elsewhere) still shows.
        let grid = SportSettings.targetStrokeRateChoices
        #expect(TargetRange.pickerChoices(grid: grid, lower: 58.5, upper: 59, for: .lower).contains(58.5))
        #expect(TargetRange.pickerChoices(grid: grid, lower: 58.5, upper: 59, for: .upper).first == 59)
    }
}
