import Foundation
import Testing

@testable import WaterKit

/// Legs that start and end by themselves (#216). Synthetic tracks east of (0, 0) at 1 Hz.
@Suite struct VoyageAutoLegsTests {
    private let voyage = UUID()

    @Test func aDepartureStartsALegAndAnArrivalEndsItAndWatchesAgain() throws {
        var auto = VoyageAutoLegs(.init(voyageID: voyage))
        #expect(auto.demand(legActive: false) == .lowPower)
        // Alongside: the first fix sets the mooring, which is saved once.
        var result = auto.ingest(fix(0, east: 0, speed: 0), legActive: false)
        #expect(result.action == nil)
        #expect(result.stateChanged)
        #expect(auto.state.mooring != nil)
        result = auto.ingest(fix(60, east: 2, speed: 0.1), legActive: false)
        #expect(result.action == nil)
        #expect(!result.stateChanged, "moved less than the save distance")

        // Motors east at 2 m/s: full GPS while the departure is checked.
        var start: VoyageAutoLegs.Action?
        for second in 0..<200 where start == nil {
            let t = 600 + Double(second)
            result = auto.ingest(fix(t, east: 2 * Double(second), speed: 2), legActive: false)
            start = result.action
            if start == nil { #expect(auto.demand(legActive: false) == .navigation) }
        }
        guard case .startLeg(let at, let positions) = try #require(start) else {
            Issue.record("Expected a leg start")
            return
        }
        #expect(at == 600)
        #expect(positions.first?.timestamp == 600)
        #expect(result.stateChanged)
        #expect(auto.state == .init(voyageID: voyage, departed: true, mooring: nil))
        #expect(auto.phase == .underway)

        // Under way in the new leg, then stops for 10 minutes.
        var end: VoyageAutoLegs.Action?
        for second in 0..<700 where end == nil {
            let t = 1000 + Double(second)
            let moving = second < 60
            result = auto.ingest(
                fix(t, east: 1000 + (moving ? 2 * Double(second) : 120), speed: moving ? 2 : 0.1), legActive: true)
            end = result.action
        }
        #expect(end == .endLeg(at: 1060))
        #expect(result.stateChanged)
        #expect(!auto.state.departed)
        #expect(auto.state.mooring != nil)
        #expect(auto.phase == .moored)
        #expect(auto.demand(legActive: false) == .lowPower)
    }

    @Test func aLegStartedByHandStartsMooredAndDepartsWithoutAnotherLeg() {
        var auto = VoyageAutoLegs(.init(voyageID: voyage))
        // Loading at the dock for 15 minutes is not an arrival.
        for t in stride(from: 0.0, to: 900, by: 1) {
            #expect(auto.ingest(fix(t, east: 0, speed: 0), legActive: true).action == nil)
        }
        #expect(auto.demand(legActive: true) == .navigation)
        var departed = false
        for second in 0..<200 {
            let result = auto.ingest(fix(900 + Double(second), east: 2 * Double(second), speed: 2), legActive: true)
            #expect(result.action == nil, "the leg is already recording")
            departed = departed || auto.state.departed
        }
        #expect(departed)
        #expect(auto.phase == .underway)
    }

    @Test func aRelaunchResumesUnderWayOrMooredAtTheSavedMooring() {
        let mooring = VoyageMooring(latitude: 0, longitude: 0)
        let underway = VoyageAutoLegs(.init(voyageID: voyage, departed: true))
        #expect(underway.phase == .underway)
        var moored = VoyageAutoLegs(.init(voyageID: voyage, mooring: mooring))
        #expect(moored.phase == .moored)
        // 90 m from the saved mooring wakes it: the mooring came back.
        _ = moored.ingest(fix(0, east: 90, speed: 0), legActive: false)
        #expect(moored.phase == .departing)
    }

    @Test func theStoreSavesTheStateBesideTheIndexAndForgetsAnUnknownVoyage() throws {
        let folder = try TempFolder()
        var store = try VoyageStore(root: folder.url)
        let voyage = try store.createVoyage(named: "Synthetic passage")
        #expect(store.autoLegs == nil)
        #expect(throws: VoyageStore.StoreError.unknownVoyage) { try store.setAutoLegs(.init(voyageID: UUID())) }
        let state = VoyageAutoLegs.State(
            voyageID: voyage.id, departed: false, mooring: VoyageMooring(latitude: 10, longitude: -30))
        try store.setAutoLegs(state)
        let url = folder.url.appendingPathComponent("auto-legs.json")
        let json = try #require(String(data: Data(contentsOf: url), encoding: .utf8))
        let expected =
            #"{"departed":false,"mooring":{"latitude":10,"longitude":-30},"version":1,"#
            + #""voyageID":"\#(voyage.id.uuidString)"}"#
        #expect(json == expected)
        #expect(try VoyageStore(root: folder.url).autoLegs == state)

        // Another version's file is ignored, not an error.
        try Data(json.replacingOccurrences(of: #""version":1"#, with: #""version":2"#).utf8).write(to: url)
        #expect(try VoyageStore(root: folder.url).autoLegs == nil)

        try store.setAutoLegs(nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        try store.setAutoLegs(nil)
        #expect(try VoyageStore(root: folder.url).autoLegs == nil)
    }

    @Test func anArrivalEndsTheLegAtTheStopAndDropsTheFixesAfterIt() throws {
        let folder = try TempFolder()
        var store = try VoyageStore(root: folder.url)
        let voyage = try store.createVoyage(named: "Synthetic passage")
        let leg = try store.startLeg(in: voyage.id, at: 100)
        for t in [101.0, 110, 120, 130] { try store.record(fix(t, east: t, speed: 3)) }
        // Stopped from 140: kept once a minute.
        for t in stride(from: 140.0, through: 800, by: 1) { try store.record(fix(t, east: 140, speed: 0)) }
        #expect(try store.track(for: leg).map(\.position.timestamp).filter { $0 > 130 }.count == 11)

        let finished = try store.endLeg(arrivedAt: 140)
        #expect(finished.endedAt == 140)
        #expect(finished.endingGap == nil)
        #expect(store.activeLeg == nil)
        #expect(try store.track(for: leg).map(\.position.timestamp) == [101, 110, 120, 130])
        #expect(try VoyageStore(root: folder.url).track(for: leg).count == 4)
    }

    @Test func anArrivalBeforeTheFirstSavedFixEndsAnEmptyLegAtItsStart() throws {
        let folder = try TempFolder()
        var store = try VoyageStore(root: folder.url)
        let voyage = try store.createVoyage(named: "Synthetic passage")
        let leg = try store.startLeg(in: voyage.id, at: 100)
        try store.record(fix(150, east: 0, speed: 0))
        let finished = try store.endLeg(arrivedAt: 90)
        #expect(finished.endedAt == 100)
        #expect(try store.track(for: leg).isEmpty)
    }

    @Test func anActionThatFailsComesAgainWithTheNextFix() throws {
        // The recorder keeps the detector from before a start or end it couldn't save; the
        // next fix gives the same action again.
        var auto = VoyageAutoLegs(.init(voyageID: voyage))
        _ = auto.ingest(fix(0, east: 0, speed: 0), legActive: false)
        var before = auto
        var start: VoyageAutoLegs.Action?
        var fired = 0.0
        for second in 0..<200 where start == nil {
            before = auto
            fired = Double(second)
            start = auto.ingest(fix(600 + fired, east: 2 * fired, speed: 2), legActive: false).action
        }
        guard case .startLeg(let at, _) = try #require(start) else {
            Issue.record("Expected a leg start")
            return
        }
        var retry = before
        let next = retry.ingest(fix(601 + fired, east: 2 * (fired + 1), speed: 2), legActive: false).action
        guard case .startLeg(let retriedAt, _) = try #require(next) else {
            Issue.record("Expected the leg start again")
            return
        }
        #expect(retriedAt == at)

        auto = retry
        var end: VoyageAutoLegs.Action?
        for second in 0..<700 where end == nil {
            before = auto
            fired = Double(second)
            end = auto.ingest(fix(1000 + fired, east: 1000, speed: 0.1), legActive: true).action
        }
        let arrival = try #require(end)
        retry = before
        #expect(retry.ingest(fix(1001 + fired, east: 1000, speed: 0.1), legActive: true).action == arrival)
    }

    @Test func anArrivalThatCannotSaveTheIndexKeepsTheLegAndItsFixes() throws {
        let folder = try TempFolder()
        var store = try VoyageStore(root: folder.url)
        let voyage = try store.createVoyage(named: "Synthetic passage")
        let leg = try store.startLeg(in: voyage.id, at: 100)
        for t in [101.0, 110, 120, 130] { try store.record(fix(t, east: t, speed: 3)) }
        for t in stride(from: 140.0, through: 800, by: 1) { try store.record(fix(t, east: 140, speed: 0)) }
        let saved = try store.track(for: leg).count

        let index = try breakIndex(in: folder)
        #expect(throws: (any Error).self) { try store.endLeg(arrivedAt: 140) }
        #expect(store.activeLeg?.id == leg.id)
        try restoreIndex(index, in: folder)
        let reopened = try VoyageStore(root: folder.url)
        #expect(reopened.activeLeg?.id == leg.id)
        #expect(try reopened.track(for: leg).count == saved, "no fix was dropped")
    }

    @Test func anEndedLegIgnoresFixesSavedAfterItsEnd() throws {
        // A crash after an arrival saved the index, before the fixes after it were removed.
        let folder = try TempFolder()
        var store = try VoyageStore(root: folder.url)
        let voyage = try store.createVoyage(named: "Synthetic passage")
        let leg = try store.startLeg(in: voyage.id, at: 100)
        for t in [101.0, 110, 120, 130] { try store.record(fix(t, east: t, speed: 3)) }
        let journal = folder.url.appendingPathComponent("\(leg.id.uuidString.lowercased()).ndjson")
        let before = try Data(contentsOf: journal)
        for t in [140.0, 200, 260] { try store.record(fix(t, east: 140, speed: 0)) }
        let after = try Data(contentsOf: journal)
        _ = try store.endLeg(arrivedAt: 135)
        try after.write(to: journal)
        #expect(try Data(contentsOf: journal).count > before.count)

        let reopened = try VoyageStore(root: folder.url)
        let ended = try #require(reopened.voyages.first?.legs.first)
        #expect(try reopened.track(for: ended).map(\.position.timestamp) == [101, 110, 120, 130])
    }

    @Test func endingALegByHandStopsAutoLegsFirstAndRestoresThemIfItFails() throws {
        let folder = try TempFolder()
        var store = try VoyageStore(root: folder.url)
        let voyage = try store.createVoyage(named: "Synthetic passage")
        let leg = try store.startLeg(in: voyage.id, at: 100)
        try store.record(fix(101, east: 0, speed: 3))
        let state = VoyageAutoLegs.State(voyageID: voyage.id, departed: true)
        try store.setAutoLegs(state)
        let autoFile = folder.url.appendingPathComponent("auto-legs.json")

        // The index can't be saved: the leg stays active and so do its auto legs.
        let index = try breakIndex(in: folder)
        #expect(throws: (any Error).self) { try store.endLeg(at: 200, stoppingAutoLegs: true) }
        #expect(store.activeLeg?.id == leg.id)
        #expect(store.autoLegs == state)
        #expect(FileManager.default.fileExists(atPath: autoFile.path))
        try restoreIndex(index, in: folder)

        // Saved: the auto legs are gone before the leg's end, and stay gone after a relaunch.
        try store.endLeg(at: 200, stoppingAutoLegs: true)
        #expect(store.activeLeg == nil)
        #expect(store.autoLegs == nil)
        #expect(!FileManager.default.fileExists(atPath: autoFile.path))
        #expect(try VoyageStore(root: folder.url).autoLegs == nil)
    }

    /// Puts a non-empty folder where index.json goes, so saving it fails; returns the file.
    private func breakIndex(in folder: TempFolder) throws -> Data {
        let url = folder.url.appendingPathComponent("index.json")
        let data = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: url.appendingPathComponent("blocker"))
        return data
    }

    private func restoreIndex(_ data: Data, in folder: TempFolder) throws {
        let url = folder.url.appendingPathComponent("index.json")
        try FileManager.default.removeItem(at: url)
        try data.write(to: url)
    }

    private func fix(_ time: Double, east: Double, speed: Double) -> VoyagePosition {
        let point = Geo.destination(lat: 0, lon: 0, bearing: 90, distance: east)
        return VoyagePosition(
            timestamp: time, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: speed,
            course: 90)
    }
}
