import SwiftUI
import WaterKit
import XCTest

@testable import MadeGood

/// Unit checks for the iPhone fixes from the 1.0.0 design review.
@MainActor
final class DesignReviewTests: XCTestCase {
    private func luminance(_ color: Color, dark: Bool) -> Double {
        var environment = EnvironmentValues()
        environment.colorScheme = dark ? .dark : .light
        let resolved = color.resolve(in: environment)
        return 0.2126 * Double(resolved.linearRed) + 0.7152 * Double(resolved.linearGreen)
            + 0.0722 * Double(resolved.linearBlue)
    }

    private func contrast(_ a: Color, _ b: Color, dark: Bool) -> Double {
        let (la, lb) = (luminance(a, dark: dark), luminance(b, dark: dark))
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    func testMinimalOverviewKeepsInkInsideTheStrip() throws {
        try checkMinimalStrip(width: 68)
        try checkMinimalStrip(width: 84)
    }

    private func checkMinimalStrip(width: Int) throws {
        let thumbnail = StartHeaderThumbnail(option: .minimal, sports: [.sailing], outing: nil, warning: false)
            .frame(width: CGFloat(width))
        let renderer = ImageRenderer(content: thumbnail)
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: 40, bitsPerComponent: 8,
            bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        // Draw directly into the bitmap we inspect, avoiding an intermediate image
        // and a second color conversion on the simulator.
        renderer.render(rasterizationScale: 1) { size, draw in
            XCTAssertEqual(size, CGSize(width: width, height: 40))
            draw(context)
        }
        context.flush()
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        // Pearl glyphs on petrol should leave both ends of the strip clear.
        let ink = (0..<width).filter { x in (12..<28).contains { y in pixels[y * width + x] > 150 } }
        XCTAssertFalse(ink.isEmpty, "No visible reading at width \(width)")
        XCTAssertTrue(ink.allSatisfy { (6..<(width - 6)).contains($0) }, "Reading touches the edge: \(ink)")
    }

    func testHiddenSensorSeriesKeepsShortReplayInSeconds() {
        let end = ChartSeries.visibleEnd([155.0], time: \.self)
        XCTAssertEqual(SessionTimeTicks(duration: 30, latestSample: end).seconds(), [0, 10, 20, 30])
        XCTAssertEqual(ChartSeries.visibleEnd([10.0, 155.0], time: \.self), 155)
    }

    func testLiveBestsAddOnlyQualifyingLongerResults() {
        var readings = SpeedCategoryReadings(SpeedCategories())
        XCTAssertEqual(readings.liveRows.map(\.id), ["speed.2s", "speed.10s"])
        readings.best100m = 8
        readings.alpha500 = 6
        XCTAssertEqual(readings.liveRows.map(\.id), ["speed.2s", "speed.10s", "speed.100m", "speed.alpha500"])
        XCTAssertNil(readings.rows.first { $0.id == "speed.nm" }?.value)
    }

    func testLateSampleSwitchesAllChartsToMinutes() {
        let axis = SessionTimeTicks(duration: 100, latestSample: 200)
        XCTAssertNil(axis.seconds())
        XCTAssertNil(axis.seconds(endSeconds: 110))
        XCTAssertNil(axis.seconds(endSeconds: 200))
    }

    func testShortOutingsUseWholeSecondTicks() {
        XCTAssertEqual(SessionTimeTicks(duration: 24.8).seconds(), [0, 5, 10, 15, 20])
        XCTAssertEqual(SessionTimeTicks(duration: 4).seconds(), [0, 1, 2, 3, 4])
        XCTAssertEqual(SessionTimeTicks(duration: 119).seconds(), [0, 30, 60, 90])
        XCTAssertEqual(SessionTimeTicks(duration: 100).seconds(endSeconds: 150), [0, 30, 60, 90, 120, 150])
        XCTAssertNil(SessionTimeTicks(duration: 100).seconds(endSeconds: 1_200))
        XCTAssertNil(SessionTimeTicks(duration: 120).seconds())
        XCTAssertNil(SessionTimeTicks(duration: 0).seconds())
    }

    func testStartCardShowsUpperBoundForDistancesThatRoundToZero() {
        let now = Date()
        XCTAssertEqual(LastSessionText.text(distance: 5, date: now, unit: .nauticalMiles, now: now), "<0.01 nm · Today")
        XCTAssertEqual(LastSessionText.text(distance: 10, date: now, unit: .nauticalMiles, now: now), "0.01 nm · Today")
        XCTAssertEqual(LastSessionText.text(distance: 0.1, date: now, unit: .metric, now: now), "<1 m · Today")
        XCTAssertEqual(LastSessionText.text(distance: 5, date: now, unit: .metric, now: now), "5 m · Today")
    }

    func testStartWarningTextOnCardAndCanvas() {
        for dark in [false, true] {
            var environment = EnvironmentValues()
            environment.colorScheme = dark ? .dark : .light
            // The amber warning has more green relative to red than the coral speed label.
            let warning = Theme.startWarning.resolve(in: environment)
            let speed = Theme.Metric.speed.resolve(in: environment)
            XCTAssertGreaterThan(warning.green / warning.red - speed.green / speed.red, 0.15)
            for background in [Theme.card, Theme.canvas] {
                XCTAssertGreaterThanOrEqual(contrast(Theme.startWarning, background, dark: dark), 4.5)
            }
        }
    }

    func testLiveRecordingPaletteContrast() {
        XCTAssertGreaterThanOrEqual(contrast(Theme.deepSea, Theme.coral, dark: true), 4.5)
        for background in [Theme.deepSea, Theme.petrol] {
            XCTAssertGreaterThanOrEqual(contrast(Theme.pearl, background, dark: true), 4.5)
        }
        // The crest uses the dark canvas behind target badges in both appearances.
        XCTAssertGreaterThanOrEqual(contrast(Theme.Target.onTarget, Theme.canvas, dark: true), 4.5)
        XCTAssertGreaterThanOrEqual(contrast(Theme.Target.low, Theme.canvas, dark: true), 3)
        XCTAssertGreaterThanOrEqual(contrast(Theme.Target.highLine, Theme.canvas, dark: true), 3)
    }

    func testSettingsCaptionsOnCardsAndCanvas() {
        for dark in [false, true] {
            XCTAssertGreaterThanOrEqual(contrast(Theme.canvas, Theme.weatherAction, dark: dark), 4.5)
        }
        for dark in [false, true] {
            for surface in [Theme.card, Theme.canvas] {
                XCTAssertGreaterThanOrEqual(contrast(Theme.caption, surface, dark: dark), 4.5)
            }
        }
    }

    /// #3: the MOB card's white text holds 4.5:1 in Light and Dark; system red did not.
    func testManOverboardRedHoldsSmallTextContrast() {
        for dark in [false, true] {
            let ratio = contrast(.white, Theme.manOverboard, dark: dark)
            XCTAssertGreaterThanOrEqual(ratio, 4.5, "dark: \(dark), \(ratio):1")
        }
        XCTAssertLessThan(contrast(.white, Color(UIColor.systemRed), dark: false), 4.5)
    }

    /// #8: until the user changes the setting, the button shows for the boat sports only.
    func testManOverboardButtonDefaultsToBoatSports() {
        for sport in Sport.allCases {
            let expected = sport == .sailing || sport == .motorboating
            XCTAssertEqual(UserSettings.showsManOverboardButton(choice: nil, sport: sport), expected, "\(sport)")
            XCTAssertTrue(UserSettings.showsManOverboardButton(choice: true, sport: sport))
            XCTAssertFalse(UserSettings.showsManOverboardButton(choice: false, sport: sport))
        }
        XCTAssertFalse(UserSettings.showsManOverboardButton(choice: nil, sport: nil))
        XCTAssertTrue(UserSettings.showsManOverboardButton(choice: true, sport: nil))
    }

    /// #9: History totals use the unit most of their sessions use, the newest on a tie.
    func testHistoryTotalsUseTheMostCommonUnit() {
        let display: (Sport) -> LiveDisplay = LiveDisplay.standard(for:)
        let nautical = LiveDisplay.standard(for: .sailing).distance
        let metric = LiveDisplay.standard(for: .kayak).distance
        XCTAssertNotEqual(nautical, metric)
        XCTAssertEqual(HistoryView.sharedDisplay(sports: [.sailing], display: display).distance, nautical)
        XCTAssertEqual(
            HistoryView.sharedDisplay(sports: [.kayak, .sailing, .windsurfing], display: display).distance, nautical)
        XCTAssertEqual(HistoryView.sharedDisplay(sports: [.kayak, .sailing], display: display).distance, metric)
        XCTAssertEqual(HistoryView.sharedDisplay(sports: [], display: display).distance, metric)
    }
}
