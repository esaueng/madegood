import XCTest

/// Offline charts (#380) with the demo's synthetic regions (`-demoCharts`): no network.
/// Download a region, see its out-of-date label on the chart, delete it; and the route
/// dashboard on a chart (`-demoChartInstalled`).
final class PhoneChartsUITests: XCTestCase {
    @MainActor func testDownloadsViewsAndDeletesARegion() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demoSession", "-resetSettings", "-resetManOverboard", "-demoCharts"]
        app.launchEnvironment["MADEGOOD_TEST_VOYAGES"] = UUID().uuidString
        launchFresh(app)

        let tab = app.tabBars.buttons["Voyages"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        let charts = element("voyages.charts", in: app)
        XCTAssertTrue(charts.waitForExistence(timeout: 10))
        charts.tap()
        XCTAssertTrue(app.staticTexts["No Charts"].waitForExistence(timeout: 10))

        // The region picker, and the disclosure before anything downloads.
        element("charts.downloadRegion", in: app).tap()
        let region = app.buttons.matching(identifier: "charts.region.ncds_99a").firstMatch
        XCTAssertTrue(region.waitForExistence(timeout: 10))
        attachDiagnostics("chart region picker", app: app)
        region.tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(
            alert.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "sees your IP address")).firstMatch
                .exists, alert.debugDescription)
        alert.buttons["Download"].firstMatch.tap()

        // On this iPhone, with NOAA's frozen date called out.
        let chart = element("charts.chart.ncds_99a", in: app)
        XCTAssertTrue(chart.waitForExistence(timeout: 15))
        XCTAssertTrue(chart.label.contains("Region 99a"), chart.label)
        XCTAssertTrue(chart.label.contains("Out of date"), chart.label)

        // The chart, with its labels.
        element("charts.view", in: app).tap()
        XCTAssertTrue(element("chart.notForNavigation", in: app).waitForExistence(timeout: 10))
        let source = element("chart.source", in: app)
        XCTAssertTrue(source.waitForExistence(timeout: 10))
        XCTAssertTrue(source.label.hasPrefix("NOAA chart · "), source.label)
        XCTAssertTrue(source.label.hasSuffix("out of date"), source.label)
        attachDiagnostics("chart viewer", app: app)
        app.navigationBars.buttons.firstMatch.tap()

        // Delete.
        XCTAssertTrue(chart.waitForExistence(timeout: 10))
        chart.swipeLeft()
        app.buttons["Delete"].tap()
        XCTAssertTrue(app.staticTexts["No Charts"].waitForExistence(timeout: 10))
    }

    @MainActor func testTheRouteDashboardShowsTheChart() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-demoSession", "-resetSettings", "-resetManOverboard", "-demoFollow", "-demoCharts",
            "-demoChartInstalled",
        ]
        app.launchEnvironment["MADEGOOD_TEST_VOYAGES"] = UUID().uuidString
        launchFresh(app)

        let tab = app.tabBars.buttons["Voyages"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        let following = element("voyages.following", in: app)
        XCTAssertTrue(following.waitForExistence(timeout: 15))
        following.tap()

        XCTAssertTrue(element("follow.notForNavigation", in: app).waitForExistence(timeout: 10))
        let source = element("chart.source", in: app)
        XCTAssertTrue(source.waitForExistence(timeout: 15))
        XCTAssertTrue(source.label.hasSuffix("out of date"), source.label)
        XCTAssertTrue(element("chart.map", in: app).exists)
        XCTAssertTrue(element("follow.orientationLabel", in: app).exists)
        attachDiagnostics("route dashboard on a chart", app: app)
    }
}
