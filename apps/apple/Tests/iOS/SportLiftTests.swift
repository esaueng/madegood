import WaterKit
import XCTest

@testable import MadeGood

final class SportLiftTests: XCTestCase {
    func testShortCardCrossesTallerRowOnce() {
        let short = CGRect(x: 0, y: 0, width: 320, height: 60)
        let tall = CGRect(x: 0, y: 68, width: 320, height: 120)
        var lift = SportLift(sport: .sup, frame: short, centerY: short.midY, order: [.sup, .sailing])
        let frames: [Sport: CGRect] = [.sup: short, .sailing: tall]
        lift.update(translation: 60, frames: frames)
        XCTAssertEqual(lift.order, [.sup, .sailing])
        lift.update(translation: 99, frames: frames)
        XCTAssertEqual(lift.order, [.sailing, .sup])
        let swapped: [Sport: CGRect] = [.sailing: tall.offsetBy(dx: 0, dy: -68), .sup: short.offsetBy(dx: 0, dy: 128)]
        lift.update(translation: 100, frames: swapped)
        XCTAssertEqual(lift.order, [.sailing, .sup])
        lift.update(translation: 20, frames: swapped)
        XCTAssertEqual(lift.order, [.sup, .sailing])
    }

    func testEdgeScrollingFollowsDragDirection() {
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 400)
        let card = CGRect(x: 0, y: 340, width: 320, height: 60)
        var lift = SportLift(sport: .sup, frame: card, centerY: card.midY, order: [.sup, .canoe])
        let frames: [Sport: CGRect] = [.sup: card, .canoe: card.offsetBy(dx: 0, dy: 68)]
        lift.update(translation: -2, frames: frames)
        XCTAssertNil(lift.scrollTarget(in: bounds, frames: frames))
        lift.update(translation: 2, frames: frames)
        XCTAssertEqual(lift.scrollTarget(in: bounds, frames: frames), .canoe)
        lift.update(translation: 15, frames: frames)
        lift.update(translation: 5, frames: frames)
        XCTAssertNil(lift.scrollTarget(in: bounds, frames: frames))
    }
}
