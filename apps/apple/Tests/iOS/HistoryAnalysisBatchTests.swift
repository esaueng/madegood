import WaterKit
import XCTest

@testable import MadeGood

/// #244: History hands over each analyzed recording rather than waiting for the whole
/// batch, newest first, so one slow recording no longer hides every session's metrics.
final class HistoryAnalysisBatchTests: XCTestCase {
    private func source(_ name: String, startedAt: Double?) -> SessionLibrary.Source {
        let meta = startedAt.map { start in
            RawFormat.Meta(
                sessionId: UUID(), sport: .kayak, startedAt: start, endedAt: start + 600,
                device: .init(kind: "phone", model: "iPhone0,0", os: "iOS 26.0"), app: .init(version: "0", build: "0"))
        }
        let folder = URL(fileURLWithPath: "/recordings/\(name)", isDirectory: true)
        return SessionLibrary.Source(
            entry: RecordingStore.Entry(folder: folder, meta: meta, revision: []), savedTrim: .original,
            windFromDegreesTrue: nil)
    }

    func testRecordingsAreAnalyzedNewestFirst() {
        let old = source("old", startedAt: 946_684_800)
        let new = source("new", startedAt: 946_771_200)
        let middle = source("middle", startedAt: 946_728_000)
        let unreadable = source("unreadable", startedAt: nil)
        let order = SessionLibrary.analysisOrder([old, unreadable, new, middle]).map(\.entry.folder.lastPathComponent)
        XCTAssertEqual(order, ["new", "middle", "old", "unreadable"])
        // Equal start times keep one order, whatever order the set gave them in.
        let twin = source("twin", startedAt: 946_684_800)
        XCTAssertEqual(SessionLibrary.analysisOrder([old, twin]), SessionLibrary.analysisOrder([twin, old]))
    }

    func testTheFirstResultIsHandedOverAtOnceThenAtMostEveryInterval() {
        let start = ContinuousClock.now
        var batches = SessionLibrary.AnalysisBatches(interval: .milliseconds(500))
        XCTAssertTrue(batches.shouldDeliver(at: start, isLast: false), "the first result shows at once")
        XCTAssertFalse(batches.shouldDeliver(at: start + .milliseconds(100), isLast: false))
        XCTAssertFalse(batches.shouldDeliver(at: start + .milliseconds(499), isLast: false))
        XCTAssertTrue(batches.shouldDeliver(at: start + .milliseconds(500), isLast: false))
        XCTAssertFalse(batches.shouldDeliver(at: start + .milliseconds(600), isLast: false))
        // The last result always goes, with whatever is waiting.
        XCTAssertTrue(batches.shouldDeliver(at: start + .milliseconds(700), isLast: true))
    }
}
