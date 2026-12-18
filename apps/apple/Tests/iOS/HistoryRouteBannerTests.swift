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
    private func drawn(_ route: HistoryRoute, in size: CGSize, inset: CGFloat) -> [CGPoint] {
        let fit = HistoryRouteBanner.fit(route, in: size, inset: inset)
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
}
