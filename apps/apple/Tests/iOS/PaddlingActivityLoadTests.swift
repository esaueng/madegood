import WaterKit
import XCTest

@testable import MadeGood

/// History's replay of a paddling recording (`SessionLibrary.Source.analyze`) reads the
/// motion evidence once and caches it. A recording without motion is still read: it has
/// empty evidence, which is cached too, rather than being taken for an unreadable one and
/// streamed again on every load.
final class PaddlingActivityLoadTests: XCTestCase {
    private var folder: URL!
    private var sessionId = UUID()

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PaddlingActivityLoad-" + UUID().uuidString, isDirectory: true)
        let start = 946_684_800.0
        let meta = RawFormat.Meta(
            sessionId: sessionId, sport: .kayak, startedAt: start, endedAt: start + 60,
            device: .init(kind: "phone", model: "iPhone0,0", os: "iOS 26.0"), app: .init(version: "0", build: "0"))
        let fixes = (0..<60).map { second -> GPSFix in
            let point = Geo.destination(lat: 10, lon: -30, bearing: 90, distance: Double(second) * 1.5)
            return GPSFix(
                t: Double(second), latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: 1.5,
                course: 90)
        }
        try RawSessionWriter.write(
            RawSession(meta: meta, gps: fixes, motion: [], hr: [], events: []), to: folder)
    }

    override func tearDown() {
        SessionLibrary.activityCache.remove(sessionId: sessionId)
        try? FileManager.default.removeItem(at: folder)
    }

    func testARecordingWithoutMotionHasEmptyEvidence() throws {
        let entry = RecordingStore.entry(in: folder)
        XCTAssertNotNil(entry.meta)
        let source = SessionLibrary.Source(entry: entry, savedTrim: .original)
        let loaded = try XCTUnwrap(source.analyze())
        // Before: nil, as if the motion could not be read, so nothing was cached.
        XCTAssertEqual(loaded.activity, PaddlingActivity())
        XCTAssertFalse(loaded.hasMotion)
        XCTAssertEqual(
            SessionLibrary.activityCache.activity(sessionId: sessionId, revision: entry.revision), PaddlingActivity())

        let detailed = try XCTUnwrap(source.analyze(detectingStrokes: true))
        XCTAssertEqual(detailed.strokeDetection?.strokes.count, 0)
        XCTAssertFalse(detailed.hasMotion)
    }
}
