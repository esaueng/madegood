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

    @MainActor
    func testResultsAreHandedOverAtOnceThenWhenTheWindowEnds() async throws {
        var delivered: [[String]] = []
        let handOver = AnalysisHandOver<String>(interval: .milliseconds(300)) { delivered.append($0) }
        handOver.add("newest", isLast: false)
        XCTAssertEqual(delivered, [["newest"]], "the first result shows at once")
        handOver.add("second", isLast: false)
        handOver.add("third", isLast: false)
        XCTAssertEqual(delivered.count, 1, "inside the window the results wait")
        // The next recording takes long: the waiting ones go when the window ends, not
        // when it finishes. Waits for it rather than for a fixed time, for a busy runner.
        let deadline = ContinuousClock.now + .seconds(5)
        while delivered.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(delivered, [["newest"], ["second", "third"]])
    }

    @MainActor
    func testTheLastResultOfARunGoesAtOnceWithWhatIsWaiting() {
        var delivered: [[String]] = []
        let handOver = AnalysisHandOver<String>(interval: .seconds(60)) { delivered.append($0) }
        handOver.add("newest", isLast: false)
        handOver.add("second", isLast: false)
        handOver.add("oldest", isLast: true)
        XCTAssertEqual(delivered, [["newest"], ["second", "oldest"]])
        // The window's timer was cancelled: nothing goes twice.
        handOver.flush()
        XCTAssertEqual(delivered.count, 2)
    }
}
