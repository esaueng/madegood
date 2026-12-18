import Foundation
import Testing

@testable import WaterKit

/// What device sync writes into a voyage library, and the record bodies it sends (#123).
/// Synthetic positions east of (0, 0).
@Suite struct VoyageSyncTests {
    // MARK: Store

    @Test func aVoyageIsAddedOrRenamed() throws {
        let folder = try TempFolder()
        var store = try VoyageStore(root: folder.url)
        let id = UUID()
        try store.putVoyage(id: id, name: " Passage ")
        #expect(store.voyages.map(\.name) == ["Passage"])
        try store.addLogEntry(VoyageLogEntry(time: 10, text: "Cast off"), to: id)
        try store.putVoyage(id: id, name: "Delivery")
        #expect(store.voyages.map(\.name) == ["Delivery"])
        #expect(store.voyages[0].log.map(\.text) == ["Cast off"], "the log stays")
        #expect(throws: VoyageStore.StoreError.emptyName) { try store.putVoyage(id: id, name: "  ") }
        #expect(try VoyageStore(root: folder.url).voyages.map(\.name) == ["Delivery"])
    }

    @Test func aFinishedLegIsAddedWithItsFixesInStartOrder() throws {
        let folder = try TempFolder()
        var store = try VoyageStore(root: folder.url)
        let voyage = UUID()
        let later = finished(start: 2_000, end: 3_000)
        let earlier = finished(start: 1_000, end: 1_500)
        #expect(try store.insertFinishedLeg(later, track: track(2_000, 3), voyageID: voyage, voyageName: "Passage"))
        #expect(try store.insertFinishedLeg(earlier, track: track(1_000, 2), voyageID: voyage, voyageName: "Other"))
        #expect(store.voyages.map(\.name) == ["Passage"], "added once, with the first leg's name")
        #expect(store.voyages[0].legs.map(\.id) == [earlier.id, later.id])
        #expect(try store.track(for: later).map(\.position.timestamp) == [2_000, 2_010, 2_020])
        #expect(store.activeLeg == nil)

        // A leg it has is left as it is.
        #expect(try !store.insertFinishedLeg(later, track: [], voyageID: voyage, voyageName: "Passage"))
        #expect(try store.track(for: later).count == 3)

        let reopened = try VoyageStore(root: folder.url)
        #expect(reopened.voyages[0].legs.map(\.id) == [earlier.id, later.id])
        #expect(try reopened.track(for: earlier).count == 2)
    }

    @Test func aLegRecordingHereStaysTheLast() throws {
        let folder = try TempFolder()
        var store = try VoyageStore(root: folder.url)
        let voyage = try store.createVoyage(named: "Passage")
        let active = try store.startLeg(in: voyage.id, at: 5_000)
        // Started after the leg recording here, on another phone.
        let other = finished(start: 6_000, end: 7_000)
        try store.insertFinishedLeg(other, track: track(6_000, 1), voyageID: voyage.id, voyageName: "Passage")
        #expect(store.voyages[0].legs.map(\.id) == [other.id, active.id])
        #expect(store.activeLeg?.id == active.id)
        #expect(try store.record(position(5_010)), "recording goes on")
        #expect(throws: VoyageStore.StoreError.unfinishedLeg) {
            try store.insertFinishedLeg(
                VoyageLeg(id: UUID(), startedAt: 1, endedAt: nil, endingGap: nil), track: [], voyageID: voyage.id,
                voyageName: "Passage")
        }
    }

    @Test func aLogEntryIsPutInTimeOrderOrRemoved() throws {
        let folder = try TempFolder()
        var store = try VoyageStore(root: folder.url)
        let (first, second) = (UUID(), UUID())
        let entry = VoyageLogEntry(time: 20, text: "Reefed")
        try store.putLogEntry(entry, voyageID: first, voyageName: "Passage")
        try store.putLogEntry(VoyageLogEntry(time: 10, text: "Cast off"), voyageID: first, voyageName: "Passage")
        #expect(store.voyages.map(\.name) == ["Passage"])
        #expect(store.voyages[0].log.map(\.text) == ["Cast off", "Reefed"])

        // A newer version replaces it, in whichever voyage it is in.
        var edited = entry
        edited.text = "Two reefs"
        edited.time = 5
        try store.putLogEntry(edited, voyageID: second, voyageName: "Return")
        #expect(store.voyages.first { $0.id == first }?.log.map(\.text) == ["Cast off"])
        #expect(store.voyages.first { $0.id == second }?.log.map(\.text) == ["Two reefs"])

        #expect(try store.removeLogEntry(entry.id))
        #expect(try !store.removeLogEntry(entry.id))
        #expect(store.voyages.first { $0.id == second }?.log.isEmpty == true)
        #expect(try VoyageStore(root: folder.url).voyages.flatMap(\.log).map(\.text) == ["Cast off"])
    }

    // MARK: Bodies

    @Test func bodiesRoundTrip() throws {
        let voyage = VoyageRecordBodies.VoyageRef(id: UUID(), name: "Passage")
        #expect(try VoyageRecordBodies.decodeVoyage(VoyageRecordBodies.encodeVoyage(name: "Passage")) == "Passage")

        let leg = finished(start: 1_000, end: 1_100)
        let points = track(1_000, 3) + [
            VoyageTrackPoint(position: position(1_080), gapBefore: VoyageGap(start: 1_020, end: 1_080))
        ]
        let legBody = try VoyageRecordBodies.encodeLeg(leg, track: points, voyage: voyage)
        let decoded = try VoyageRecordBodies.decodeLeg(legBody, id: leg.id)
        #expect(decoded == VoyageRecordBodies.Leg(voyage: voyage, leg: leg, track: points))
        #expect(try VoyageRecordBodies.encodeLeg(leg, track: points, voyage: voyage) == legBody, "deterministic")
        #expect(String(decoding: legBody, as: UTF8.self).components(separatedBy: "\n").count == 6)

        let entry = VoyageLogEntry(time: 1_050, text: "Reefed", fields: VoyageLogFields(reefs: 1), kind: .reef)
        let entryBody = try VoyageRecordBodies.encodeLogEntry(entry, voyage: voyage)
        #expect(
            try VoyageRecordBodies.decodeLogEntry(entryBody, id: entry.id)
                == VoyageRecordBodies.LogEntry(voyage: voyage, entry: entry))
        let object = try #require(JSONSerialization.jsonObject(with: entryBody) as? [String: Any])
        #expect(Set(object.keys) == ["entry", "version", "voyage"])
        #expect((object["voyage"] as? [String: String])?["id"] == voyage.id.uuidString.lowercased())
    }

    @Test func bodiesThisVersionCantUseAreRefused() throws {
        let voyage = VoyageRecordBodies.VoyageRef(id: UUID(), name: "Passage")
        #expect(throws: VoyageRecordBodies.Failure.unsupportedVersion) {
            try VoyageRecordBodies.decodeVoyage(Data(#"{"name":"Passage","version":2}"#.utf8))
        }
        #expect(throws: VoyageRecordBodies.Failure.invalid) {
            try VoyageRecordBodies.decodeVoyage(Data(#"{"name":" ","version":1}"#.utf8))
        }
        let leg = finished(start: 1_000, end: 1_100)
        let body = try VoyageRecordBodies.encodeLeg(leg, track: track(1_000, 2), voyage: voyage)
        #expect(throws: VoyageRecordBodies.Failure.invalid) { try VoyageRecordBodies.decodeLeg(body, id: UUID()) }
        #expect(throws: VoyageRecordBodies.Failure.invalid) {
            try VoyageRecordBodies.decodeLeg(body.dropLast(), id: leg.id)
        }
        let recording = VoyageLeg(id: UUID(), startedAt: 1, endedAt: nil, endingGap: nil)
        #expect(throws: VoyageRecordBodies.Failure.invalid) {
            try VoyageRecordBodies.encodeLeg(recording, track: [], voyage: voyage)
        }
        let backwards = VoyageLeg(id: UUID(), startedAt: 10, endedAt: 5, endingGap: nil)
        var header = try JSONEncoder().encode(
            ["version": AnyCodable(1), "voyage": AnyCodable(voyage), "leg": AnyCodable(backwards)])
        header.append(0x0A)
        #expect(throws: VoyageRecordBodies.Failure.invalid) {
            try VoyageRecordBodies.decodeLeg(header, id: backwards.id)
        }
        let entry = VoyageLogEntry(time: 1, text: "Note")
        let entryBody = try VoyageRecordBodies.encodeLogEntry(entry, voyage: voyage)
        #expect(throws: VoyageRecordBodies.Failure.invalid) {
            try VoyageRecordBodies.decodeLogEntry(entryBody, id: UUID())
        }
    }

    /// Review of #396: a leg's fixes are in time order within the leg, as a journal read for
    /// sending holds them; one outside it would be dropped when relayed, so the relayed body
    /// would differ from the one received.
    @Test func legFixesOutOfOrderOrOutsideTheLegAreRefused() throws {
        let voyage = VoyageRecordBodies.VoyageRef(id: UUID(), name: "Passage")
        let leg = finished(start: 1_000, end: 1_100)
        // A body with `extra` written after the fixes `kept`, as another device might send it.
        func body(_ kept: [VoyageTrackPoint], then extra: VoyageTrackPoint) throws -> Data {
            try VoyageRecordBodies.encodeLeg(leg, track: kept, voyage: voyage) + RawFormat.line(extra)
        }
        let cases = [
            try body(track(1_000, 2), then: track(1_101, 1)[0]),
            try body(track(1_050, 1), then: track(1_020, 1)[0]),
            try body([], then: track(999, 1)[0]),
        ]
        for data in cases {
            #expect(throws: VoyageRecordBodies.Failure.invalid) { try VoyageRecordBodies.decodeLeg(data, id: leg.id) }
        }
        let edges = track(1_000, 1) + track(1_050, 1) + track(1_050, 1) + track(1_100, 1)
        let valid = try VoyageRecordBodies.encodeLeg(leg, track: edges, voyage: voyage)
        #expect(try VoyageRecordBodies.decodeLeg(valid, id: leg.id).track == edges)

        // Writing leaves such fixes out, so every body this device sends can be read.
        let mixed = track(999, 1) + track(1_000, 1) + track(1_050, 1) + track(1_020, 1) + track(1_101, 1)
        let sent = try VoyageRecordBodies.encodeLeg(leg, track: mixed, voyage: voyage)
        #expect(try VoyageRecordBodies.decodeLeg(sent, id: leg.id).track == track(1_000, 1) + track(1_050, 1))
    }

    // MARK: Helpers

    private func finished(start: Double, end: Double) -> VoyageLeg {
        VoyageLeg(id: UUID(), startedAt: start, endedAt: end, endingGap: nil)
    }

    private func position(_ time: Double) -> VoyagePosition {
        VoyagePosition(
            timestamp: time, latitude: 0, longitude: (time - 1_000) * 1e-5, horizontalAccuracy: 5, speed: 2, course: 90)
    }

    private func track(_ start: Double, _ count: Int) -> [VoyageTrackPoint] {
        (0..<count).map { VoyageTrackPoint(position: position(start + Double($0) * 10), gapBefore: nil) }
    }
}

/// Encodes values of mixed types in one dictionary, for hand-built bodies.
private struct AnyCodable: Encodable {
    let value: any Encodable
    init(_ value: any Encodable) { self.value = value }
    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}
