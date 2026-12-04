import WaterKit
import XCTest

@testable import MadeGood

/// Review regressions: the swing gauge showed a reading the alarm disagreed with. It now
/// shows the alarm's own placement of the fix (`AnchorAlarm.placement`).
final class AnchorSwingGaugeTests: XCTestCase {
    private let radius = 40.0

    private func zone(_ distance: Double?, accuracy: Double?, usable: Bool = true, dragging: Bool = false)
        -> AnchorSwingGauge.Zone
    {
        let placement =
            usable
            ? distance.flatMap { distance in
                accuracy.map { AnchorAlarm.placement(distance: distance, accuracy: $0, radius: radius) }
            } : nil
        return AnchorSwingGauge.zone(
            placement: placement, distance: distance, accuracy: accuracy, isDragging: dragging, radius: radius)
    }

    /// Drift confirmed, then a fresh but poor fix at 20 m (±50 m): the gauge must not show
    /// the boat comfortably inside while the alarm says the anchor is dragging.
    func testDraggingWinsOverAnyFix() {
        XCTAssertEqual(zone(20, accuracy: 50, usable: false, dragging: true), .dragging)
        XCTAssertEqual(zone(10, accuracy: 3, dragging: true), .dragging)
    }

    func testAFixTooPoorToUseShowsNoPlacement() {
        XCTAssertEqual(zone(20, accuracy: 50, usable: false), .unknown)
        XCTAssertEqual(zone(nil, accuracy: nil), .unknown)
    }

    /// 30 m with ±15 m could be outside a 40 m circle: near the edge, not a petrol 75 %.
    func testTheAccuracyMarginMovesTheBoatTowardTheEdge() {
        XCTAssertEqual(zone(30, accuracy: 15), .nearEdge)
        XCTAssertEqual(zone(20, accuracy: 5), .inside)
        XCTAssertEqual(zone(36, accuracy: 0), .nearEdge)
    }

    /// Review regression: 43 m with ±1 m at a 40 m radius showed "outside" while the
    /// alarm, which allows at least 5 m of accuracy, never counted it outside. The gauge
    /// now says outside only when the alarm does.
    func testOutsideOnlyWhenTheAlarmCountsTheFixOutside() {
        XCTAssertEqual(zone(43, accuracy: 1), .possiblyOutside)
        XCTAssertEqual(zone(44, accuracy: 3), .possiblyOutside)
        XCTAssertEqual(zone(42, accuracy: 5), .possiblyOutside)
        XCTAssertEqual(zone(38, accuracy: 5), .nearEdge)
        XCTAssertEqual(zone(46, accuracy: 1), .outside)
        XCTAssertEqual(zone(66, accuracy: 25), .outside)
    }

    /// Every distance and accuracy the alarm can use: the gauge's red "outside" matches
    /// the alarm's outside exactly.
    func testTheGaugeNeverDisagreesWithTheAlarm() throws {
        let anchor = try XCTUnwrap(AnchorAlarm.Point(latitude: 0, longitude: 0))
        let alarm = try XCTUnwrap(AnchorAlarm(anchor: anchor, radius: radius))
        for distance in stride(from: 0.0, through: 80, by: 0.5) {
            for accuracy in stride(from: 0.0, through: 25, by: 0.5) {
                // The same fix as the alarm sees it: AnchorWatch hands the gauge the
                // alarm's placement and the alarm's distance.
                let point = Geo.destination(lat: 0, lon: 0, bearing: 90, distance: distance)
                let boat = try XCTUnwrap(AnchorAlarm.Point(latitude: point.lat, longitude: point.lon))
                let placement = alarm.placement(at: boat, accuracy: accuracy)
                let shown = AnchorSwingGauge.zone(
                    placement: placement, distance: alarm.reading(at: boat).distance, accuracy: accuracy,
                    isDragging: false, radius: radius)
                XCTAssertEqual(shown == .outside, placement == .outside, "\(distance) m ±\(accuracy) m")
            }
        }
    }
}
