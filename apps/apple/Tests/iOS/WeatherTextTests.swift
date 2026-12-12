import WaterKit
import XCTest

@testable import MadeGood

final class WeatherTextTests: XCTestCase {
    func testWeatherTextUsesWholeNumbersAndCompass() {
        let weather = WeatherNow(time: 0, temperature: 20, code: 1, windSpeed: 6.5, windGust: 9.5, windFrom: 225)
        let text = WeatherText(weather, speedUnit: .knots)
        XCTAssertEqual(text.headline, "Good sailing breeze")
        if Locale.current.language.languageCode == .english {
            XCTAssertTrue(text.temperature.contains("°C") || text.temperature.contains("°F"), text.temperature)
        }
        XCTAssertTrue(text.accessibilityLabel(for: .minimal).contains(text.temperature))
        XCTAssertEqual(text.wind, "13 kn SW · gusts 18")
        XCTAssertEqual(WeatherText.compass(350), "N")
        XCTAssertEqual(WeatherText.compass(-90), "W")
        XCTAssertEqual(WeatherText.when(1_000, now: 0), "soon")
    }

    func testWindHeaderUsesSourceBearingAndDisplayUnits() {
        let weather = WeatherNow(time: 0, temperature: 20, code: 1, windSpeed: 6.5, windGust: 9.5, windFrom: 225)
        let text = WeatherText(weather, speedUnit: .knots)
        XCTAssertEqual(text.windBearing, 225)
        XCTAssertEqual(text.windSpeed, "13 kn")
        XCTAssertEqual(text.gustSpeed, "18 kn")
    }

    func testWindHeaderAnnouncesSmallGustOmittedFromCompactLine() {
        let weather = WeatherNow(time: 0, temperature: 20, code: 1, windSpeed: 6.5, windGust: 7.8, windFrom: 225)
        let text = WeatherText(weather, speedUnit: .knots)
        XCTAssertEqual(text.wind, "13 kn SW")
        XCTAssertTrue(text.accessibilityLabel(for: .wind).contains("Wind from SW. 13 kn. Gusts 15 kn"))
        XCTAssertTrue(text.accessibilityLabel(for: .minimal).contains(text.wind))
    }

    func testCalmHeaderOmitsBearingAndUnavailableGust() {
        let weather = WeatherNow(time: 0, temperature: 20, code: 1, windSpeed: 0, windFrom: 90)
        let text = WeatherText(weather, speedUnit: .knots)
        XCTAssertNil(text.windBearing)
        XCTAssertNil(text.gustSpeed)
        XCTAssertEqual(text.windSpeed, "Calm")
    }

    /// Regression: a cached answer's warning is worded against the clock, not the fetch.
    func testWarningTimeFollowsTheClock() {
        let thunderAt = 1_800_003_600.0
        let weather = WeatherNow(
            time: 1_800_000_000, temperature: 20, code: 1, windSpeed: 5, windFrom: 225,
            hours: [.init(time: thunderAt, code: 95)])
        let fresh = WeatherText(weather, speedUnit: .knots, now: Date(timeIntervalSince1970: weather.time))
        XCTAssertTrue(fresh.warning?.hasPrefix("Thunder likely by ") == true, fresh.warning ?? "nil")
        let later = WeatherText(weather, speedUnit: .knots, now: Date(timeIntervalSince1970: thunderAt - 600))
        XCTAssertEqual(later.warning, "Thunder likely soon")
    }
}
