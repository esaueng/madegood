import CoreGraphics
import WaterKit
import XCTest

@testable import MadeGood

/// A History card's route fills its wide, short banner: the scale fits the route's own
/// extent on each side, undistorted and centered, never only the banner's height.
final class HistoryRouteBannerTests: XCTestCase {
    private func route(_ points: [(latitude: Double, longitude: Double)]) -> HistoryRoute {
        let fixes = points.enumerated().map { index, point in
            GPSFix(
                t: Double(index), latitude: point.latitude, longitude: point.longitude, horizontalAccuracy: 5,
                speed: 1, speedAccuracy: 0.3)
        }
        return HistoryRoute(fixSpans: [fixes[...]])!
    }

    /// Every drawn point, from the fit the banner uses.
    private func drawn(
        _ route: HistoryRoute, in size: CGSize, inset: CGFloat, fillsWidth: Bool = true
    ) -> [CGPoint] {
        let fit = HistoryRouteBanner.fit(route, in: size, inset: inset, fillsWidth: fillsWidth)
        return route.spans.joined().map {
            CGPoint(x: fit.center.x + $0.x * fit.scale, y: fit.center.y + $0.y * fit.scale)
        }
    }

    func testAnEastWestRouteSpansTheBannerWidth() {
        // Ten times wider than tall, at the equator so a degree is the same both ways.
        let points = drawn(
            route([(0, 0), (0.001, 0.005), (0, 0.01)]), in: CGSize(width: 360, height: 72), inset: 12)
        let xs = points.map(\.x)
        let ys = points.map(\.y)
        XCTAssertEqual(xs.min()!, 12, accuracy: 1e-6)
        XCTAssertEqual(xs.max()!, 348, accuracy: 1e-6)
        // Undistorted: a tenth of the width tall, centered on the banner.
        XCTAssertEqual(ys.max()! - ys.min()!, 33.6, accuracy: 1e-3)
        XCTAssertEqual((ys.max()! + ys.min()!) / 2, 36, accuracy: 1e-6)
    }

    func testATallRouteIsLimitedByTheBannerHeight() {
        let points = drawn(
            route([(0, 0), (0.01, 0.002), (0.02, 0)]), in: CGSize(width: 360, height: 72), inset: 12)
        let xs = points.map(\.x)
        let ys = points.map(\.y)
        XCTAssertEqual(ys.min()!, 12, accuracy: 1e-6)
        XCTAssertEqual(ys.max()!, 60, accuracy: 1e-6)
        XCTAssertEqual((xs.max()! + xs.min()!) / 2, 180, accuracy: 1e-6)
    }

    /// A straight line has no extent across it: its length alone sets the scale.
    func testAStraightNorthSouthLineFitsItsLength() {
        let points = drawn(route([(0, 0), (0.01, 0)]), in: CGSize(width: 360, height: 72), inset: 12)
        XCTAssertEqual(points.map(\.y).min()!, 12, accuracy: 1e-6)
        XCTAssertEqual(points.map(\.y).max()!, 60, accuracy: 1e-6)
        XCTAssertEqual(points[0].x, 180, accuracy: 1e-6)
    }

    /// Regression (#413 review): the Start screen lays labels over the banner's corners, so
    /// there the route keeps to the middle square and a wide route stays clear of them.
    func testAWideRouteKeepsToTheMiddleSquareWhenNotFillingTheWidth() {
        let points = drawn(
            route([(0, 0), (-0.001, 0.003), (-0.0017, 0.006)]), in: CGSize(width: 360, height: 88), inset: 12,
            fillsWidth: false)
        let xs = points.map(\.x)
        let ys = points.map(\.y)
        // The square is 88 wide at the middle: x from 136 to 224, inset 12 to 148...212.
        XCTAssertEqual(xs.min()!, 148, accuracy: 1e-6)
        XCTAssertEqual(xs.max()!, 212, accuracy: 1e-6)
        XCTAssertGreaterThanOrEqual(ys.min()!, 12 - 1e-6)
        XCTAssertLessThanOrEqual(ys.max()!, 76 + 1e-6)
    }
}
