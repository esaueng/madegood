import Foundation
import Testing

@testable import WaterKit

/// One-tap and hourly log entries (#122). Synthetic fixes near (10, -30).
@Suite struct VoyageQuickLogTests {
    @Test func aOneTapEntryHasItsEventThePositionAndTheMotionOfTheLastMinute() throws {
        let recent = [
            fix(0, speed: 9, course: 180),  // older than the window
            fix(70, speed: 3, course: 350),
            fix(80, speed: 3, course: 10),
            fix(110, speed: 2, course: 0),
            fix(120, speed: nil, course: nil),
        ]
        let entry = VoyageQuickLog.entry(
            .engineOn, at: 120, recent: recent, log: [], barometer: .init(pressure: 101_250, time: 100))
        #expect(entry.kind == .engineOn)
        #expect(entry.time == 120)
        #expect(entry.position == recent.last)
        #expect(entry.fields.engineOn == true)
        #expect(entry.fields.barometer == 101_250)
        let speed = try #require(entry.fields.speed)
        #expect(abs(speed - 8.0 / 3) < 1e-9, "the Doppler mean of the last minute")
        let course = try #require(entry.fields.course)
        #expect(course < 0.01 || course > 359.99, "the circular mean of 350, 10 and 0")
        #expect(!entry.isEmpty)

        let off = VoyageQuickLog.entry(.engineOff, at: 130, recent: recent, log: [], barometer: nil)
        #expect(off.fields.engineOn == false)
        #expect(off.fields.barometer == nil)
    }

    @Test func noCourseWhenSlowOrWithoutSpeedAndNoStaleBarometer() {
        let drifting = [fix(100, speed: 0.2, course: 90), fix(110, speed: 0.3, course: 270)]
        let entry = VoyageQuickLog.entry(
            .watchChange, at: 110, recent: drifting, log: [], barometer: .init(pressure: 101_000, time: 110 - 601))
        #expect(entry.fields.speed == 0.25)
        #expect(entry.fields.course == nil)
        #expect(entry.fields.barometer == nil)
        #expect(entry.fields == VoyageLogFields(speed: 0.25))

        let noLeg = VoyageQuickLog.entry(.sailChange, at: 110, recent: [], log: [], barometer: nil)
        #expect(noLeg.position == nil)
        #expect(noLeg.fields == VoyageLogFields())
        #expect(!noLeg.isEmpty)
    }

    /// Review of #400: a reef tapped on the watch that reaches the iPhone after a later one
    /// tapped there counts the later ones again.
    @Test func aLateReefCountsTheLaterOnesAgain() throws {
        let typed = VoyageLogEntry(time: 10, fields: VoyageLogFields(reefs: 0))
        let phoneReef = VoyageQuickLog.entry(.reef, at: 30, recent: [], log: [typed], barometer: nil)
        let phoneShake = VoyageQuickLog.entry(.shakeOutReef, at: 40, recent: [], log: [typed, phoneReef], barometer: nil)
        let note = VoyageLogEntry(time: 35, text: "Squall")
        let log = [typed, phoneReef, note, phoneShake]
        #expect(phoneReef.fields.reefs == 1)
        #expect(phoneShake.fields.reefs == 0)

        let watchReef = VoyageQuickLog.entry(.reef, at: 20, recent: [], log: log, barometer: nil)
        #expect(watchReef.fields.reefs == 1)
        let changed = VoyageQuickLog.reefCounts(after: watchReef, addedTo: log)
        #expect(changed.map(\.id) == [phoneReef.id, phoneShake.id])
        #expect(changed.map(\.fields.reefs) == [2, 1])
        #expect(changed.first?.kind == .reef && changed.first?.time == 30, "only the count changes")

        // An entry at the end changes nothing; nor does one that isn't a reef.
        let last = VoyageQuickLog.entry(.reef, at: 50, recent: [], log: log, barometer: nil)
        #expect(VoyageQuickLog.reefCounts(after: last, addedTo: log).isEmpty)
        let engine = VoyageQuickLog.entry(.engineOn, at: 20, recent: [], log: log, barometer: nil)
        #expect(VoyageQuickLog.reefCounts(after: engine, addedTo: log).isEmpty)
    }

    /// A later count given by hand, typed or edited, stands, and so does everything after it.
    @Test func aLateReefLeavesCountsGivenByHand() {
        let phoneReef = VoyageQuickLog.entry(.reef, at: 30, recent: [], log: [], barometer: nil)
        var edited = VoyageQuickLog.entry(.reef, at: 40, recent: [], log: [phoneReef], barometer: nil)
        edited.fields.reefs = 3
        let after = VoyageQuickLog.entry(.reef, at: 50, recent: [], log: [phoneReef, edited], barometer: nil)
        let log = [phoneReef, edited, after]
        #expect(after.fields.reefs == 4)
        let watchReef = VoyageQuickLog.entry(.reef, at: 20, recent: [], log: log, barometer: nil)
        let changed = VoyageQuickLog.reefCounts(after: watchReef, addedTo: log)
        #expect(changed.map(\.id) == [phoneReef.id])
        #expect(changed.first?.fields.reefs == 2)

        let typed = VoyageLogEntry(time: 35, fields: VoyageLogFields(reefs: 1))
        let typedLog = [phoneReef, typed, VoyageQuickLog.entry(.reef, at: 50, recent: [], log: [phoneReef, typed], barometer: nil)]
        #expect(VoyageQuickLog.reefCounts(after: watchReef, addedTo: typedLog).map(\.id) == [phoneReef.id])
    }

    /// Re-check of #400: the late entry and the recounts are one write, in place, so two
    /// entries made at the same time keep their order and the last one's count stands.
    @Test func aLateReefIsSavedWithItsRecountsInOneWriteInPlace() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var store = try VoyageStore(root: root)
        let voyage = try store.createVoyage(named: "Passage")
        try store.addLogEntry(VoyageLogEntry(time: 10, fields: VoyageLogFields(reefs: 1)), to: voyage.id)
        for _ in 0..<2 {
            let log = try #require(store.voyages.first).log
            try store.addLogEntry(
                VoyageQuickLog.entry(.shakeOutReef, at: 30, recent: [], log: log, barometer: nil), to: voyage.id)
        }
        let log = try #require(store.voyages.first).log
        #expect(log.map(\.fields.reefs) == [1, 0, 0])

        let late = VoyageQuickLog.entry(.reef, at: 20, recent: [], log: log, barometer: nil)
        let recounted = VoyageQuickLog.reefCounts(after: late, addedTo: log)
        #expect(recounted.map(\.id) == [log[1].id])
        try store.addLogEntry(late, to: voyage.id, recounted: recounted)
        let after = try #require(store.voyages.first).log
        #expect(after.map(\.id) == [log[0].id, late.id, log[1].id, log[2].id], "same-time entries keep their order")
        #expect(after.map(\.fields.reefs) == [1, 2, 1, 0])
        #expect(VoyageQuickLog.entry(.reef, at: 40, recent: [], log: after, barometer: nil).fields.reefs == 1)
        #expect(try VoyageStore(root: root).voyages.first?.log == after, "written")

        // A recount for an entry the log doesn't hold saves nothing.
        var stray = log[1]
        stray = VoyageLogEntry(id: UUID(), time: stray.time, fields: stray.fields, kind: stray.kind)
        let another = VoyageQuickLog.entry(.reef, at: 15, recent: [], log: after, barometer: nil)
        #expect(throws: VoyageStore.StoreError.self) {
            try store.addLogEntry(another, to: voyage.id, recounted: [stray])
        }
        #expect(try #require(store.voyages.first).log == after)
    }

    @Test func reefsCountFromTheLastEntryThatGaveThem() {
        let log = [
            VoyageLogEntry(time: 10, fields: VoyageLogFields(reefs: 1)),
            VoyageLogEntry(time: 20, text: "Squall ahead"),
        ]
        #expect(VoyageQuickLog.entry(.reef, at: 30, recent: [], log: log, barometer: nil).fields.reefs == 2)
        #expect(VoyageQuickLog.entry(.shakeOutReef, at: 30, recent: [], log: log, barometer: nil).fields.reefs == 0)
        #expect(VoyageQuickLog.entry(.reef, at: 30, recent: [], log: [], barometer: nil).fields.reefs == 1)
        let full = [VoyageLogEntry(time: 10, fields: VoyageLogFields(reefs: 0))]
        #expect(VoyageQuickLog.entry(.shakeOutReef, at: 30, recent: [], log: full, barometer: nil).fields.reefs == 0)
        // An entry after the tap doesn't count.
        let later = [VoyageLogEntry(time: 40, fields: VoyageLogFields(reefs: 2))]
        #expect(VoyageQuickLog.entry(.reef, at: 30, recent: [], log: later, barometer: nil).fields.reefs == 1)
    }

    @Test func theHourlyEntryIsDueOnceEachLocalHourAfterTheLegStarts() {
        let hour = 3600.0
        let start = 100 * hour + 1800  // half past
        // Not before the next hour of the leg.
        #expect(!VoyageQuickLog.hourlyDue(at: start + 1700, legStartedAt: start, lastHourly: nil, utcOffset: 0))
        #expect(VoyageQuickLog.hourlyDue(at: 101 * hour + 1, legStartedAt: start, lastHourly: nil, utcOffset: 0))
        // Once made, not again that hour.
        let made = 101 * hour + 1
        #expect(!VoyageQuickLog.hourlyDue(at: 101 * hour + 900, legStartedAt: start, lastHourly: made, utcOffset: 0))
        #expect(
            VoyageQuickLog.hourlyDue(at: 102 * hour, legStartedAt: start, lastHourly: 101 * hour + 1, utcOffset: 0))
        // Hours missed while nothing recorded give one entry, not several.
        #expect(
            VoyageQuickLog.hourlyDue(at: 105 * hour + 5, legStartedAt: start, lastHourly: 101 * hour, utcOffset: 0))
        // An entry from an earlier leg in the same hour doesn't hold back the new leg's next hour.
        #expect(
            !VoyageQuickLog.hourlyDue(at: start + 60, legStartedAt: start, lastHourly: start - 600, utcOffset: 0))
        // Local hours: at UTC+05:30 the hour begins at :30 UTC.
        let offset = 5.5 * hour
        #expect(!VoyageQuickLog.hourlyDue(at: start + 1, legStartedAt: start - 60, lastHourly: nil, utcOffset: 0))
        #expect(VoyageQuickLog.hourlyDue(at: start + 1, legStartedAt: start - 60, lastHourly: nil, utcOffset: offset))
    }

    @Test func aLibraryWithOneTapEntriesIsVersion3AndReadsBack() throws {
        let folder = try TempFolder()
        var store = try VoyageStore(root: folder.url)
        let voyage = try store.createVoyage(named: "Synthetic passage")
        try store.addLogEntry(VoyageLogEntry(time: 100, text: "Left the dock"), to: voyage.id)
        #expect(try version(in: folder) == 2)

        let entry = VoyageQuickLog.entry(
            .hourly, at: 200, recent: [fix(190, speed: 2, course: 45)], log: [],
            barometer: .init(pressure: 101_300, time: 180))
        try store.addLogEntry(entry, to: voyage.id)
        #expect(try version(in: folder) == 3)
        let json = try String(contentsOf: folder.url.appendingPathComponent("index.json"), encoding: .utf8)
        #expect(json.contains(#""kind":"hourly""#))

        let reopened = try VoyageStore(root: folder.url)
        #expect(reopened.voyages.first?.log.last == entry)
        #expect(reopened.voyages.first?.log.first?.kind == nil)

        // Without a kind left, it is written as version 2 again.
        var store2 = reopened
        try store2.deleteLogEntry(entry.id, in: voyage.id)
        #expect(try version(in: folder) == 2)
    }

    /// The recorder keeps a fix for the log, and lets it make the hourly entry due, only
    /// when `record` accepted it.
    @Test func recordAcceptsOnlyFixesTheLogMayUse() throws {
        let folder = try TempFolder()
        var store = try VoyageStore(root: folder.url)
        let voyage = try store.createVoyage(named: "Synthetic passage")
        _ = try store.startLeg(in: voyage.id, at: 100)
        #expect(try store.record(fix(101, speed: 2, course: 0), receivedAt: 101))
        // Skipped by sampling, still accepted.
        #expect(try store.record(fix(102, speed: 2, course: 0), receivedAt: 102))
        // Stamped in the future: rejected.
        #expect(try !store.record(fix(110, speed: 2, course: 0), receivedAt: 103.5))

        // Resumed after a relaunch without queued positions: nothing from before the resume.
        var resumed = try VoyageStore(root: folder.url)
        try resumed.resumeLeg(at: 3_605)
        #expect(try !resumed.record(fix(3_604, speed: 2, course: 0), receivedAt: 3_606))
        #expect(try resumed.record(fix(3_606, speed: 2, course: 0), receivedAt: 3_606))
    }

    @Test func anEditedEngineEntryFollowsItsEngineState() {
        var fields = VoyageLogFields(engineOn: false)
        #expect(VoyageQuickLog.kind(.engineOn, editedTo: fields) == .engineOff)
        fields.engineOn = true
        #expect(VoyageQuickLog.kind(.engineOff, editedTo: fields) == .engineOn)
        fields.engineOn = nil
        #expect(VoyageQuickLog.kind(.engineOn, editedTo: fields) == .engineOn)
        #expect(VoyageQuickLog.kind(.reef, editedTo: VoyageLogFields(engineOn: true)) == .reef)
        #expect(VoyageQuickLog.kind(nil, editedTo: VoyageLogFields(engineOn: true)) == nil)

        // The engine button reads the latest engine state or event.
        let log = [
            VoyageLogEntry(time: 10, fields: VoyageLogFields(engineOn: true), kind: .engineOn),
            VoyageLogEntry(time: 20, kind: .engineOff),
            VoyageLogEntry(time: 30, text: "Dolphins"),
        ]
        #expect(!VoyageQuickLog.engineRunning(log, at: 40))
        #expect(VoyageQuickLog.engineRunning(log, at: 15))
        #expect(!VoyageQuickLog.engineRunning([], at: 40))
    }

    private func version(in folder: TempFolder) throws -> Int? {
        let data = try Data(contentsOf: folder.url.appendingPathComponent("index.json"))
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["version"] as? Int
    }

    private func fix(_ time: Double, speed: Double?, course: Double?) -> VoyagePosition {
        VoyagePosition(
            timestamp: time, latitude: 10, longitude: -30, horizontalAccuracy: 5, speed: speed, course: course)
    }
}
