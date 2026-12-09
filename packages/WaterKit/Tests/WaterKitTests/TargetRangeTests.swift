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
        #expect(!SportSettings.Key.all(.sailing).contains(SportSettings.Key.targetStrokeRateLow(.sailing)))
        #expect(SportSettings.Key.all(.sup).contains(SportSettings.Key.targetSpeedHigh(.sup)))
    }

    @Test func readsTargetsTolerantly() {
        let store = SportSettingsTests.Store()
        // Launch arguments arrive as strings.
        store.values[SportSettings.Key.targetStrokeRateLow(.canoe)] = "58"
        store.values[SportSettings.Key.targetStrokeRateHigh(.canoe)] = "64"
        // One bound alone, a reversed range or an absurd speed is off.
        store.values[SportSettings.Key.targetSpeedLow(.canoe)] = 2.0
        store.values[SportSettings.Key.targetStrokeRateLow(.sup)] = 70.0
        store.values[SportSettings.Key.targetStrokeRateHigh(.sup)] = 60.0
        store.values[SportSettings.Key.targetSpeedLow(.kayak)] = 2.0
        store.values[SportSettings.Key.targetSpeedHigh(.kayak)] = 90.0
        #expect(SportSettings(sport: .canoe, reading: store.read).targetStrokeRate == TargetRange(lower: 58, upper: 64))
        #expect(SportSettings(sport: .canoe, reading: store.read).targetSpeed == nil)
        #expect(SportSettings(sport: .sup, reading: store.read) == .standard(for: .sup))
        #expect(SportSettings(sport: .kayak, reading: store.read) == .standard(for: .kayak))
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
}
