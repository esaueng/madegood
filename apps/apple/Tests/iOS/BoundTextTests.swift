import WaterKit
import XCTest

@testable import MadeGood

/// What a paddling target bound shows and what VoiceOver reads (design review TGT-14, and
/// the #286 review): a bound between the picker's steps shows as "≈", and its spoken label
/// never matches a step's, so picking the step beside it can't be mistaken for keeping it.
final class BoundTextTests: XCTestCase {
    private func speed(_ metresPerSecond: Double, in unit: SpeedUnit) -> (shown: String, spoken: String, value: String)
    {
        let grid = SportSettings.targetSpeedChoices(in: unit)
        let display = unit.fromSI(metresPerSecond)
        return (
            BoundText.text(display, grid: grid, symbol: unit.symbol),
            BoundText.spoken(display, grid: grid, symbol: unit.symbol),
            BoundText.value(display, grid: grid, symbol: unit.symbol)
        )
    }

    func testOffGridKnotsReadWithTwoDecimals() {
        // 2 m/s is 3.8877 kn, between the 3.5 and 4 kn steps.
        let bound = speed(2, in: .knots)
        XCTAssertEqual(bound.shown, "≈3.9 kn")
        XCTAssertEqual(bound.spoken, "Current, 3.89 kn")
        XCTAssertEqual(bound.value, "3.89 kn")
    }

    func testOffGridBoundNextToAStepNeverReadsAsTheStep() {
        // 1.8 m/s is 3.49892 kn: two decimals would read "3.5 kn", the step beside it.
        let bound = speed(1.8, in: .knots)
        XCTAssertEqual(bound.shown, "≈3.5 kn")
        XCTAssertEqual(bound.spoken, "Current, 3.499 kn")
        XCTAssertEqual(bound.value, "3.499 kn")
    }

    func testOtherUnits() {
        // 1.39 m/s is 5.004 km/h, beside the 5 km/h step.
        XCTAssertEqual(speed(1.39, in: .kilometresPerHour).spoken, "Current, 5.004 km/h")
        XCTAssertEqual(speed(1.39, in: .kilometresPerHour).shown, "≈5 km/h")
        // 1 m/s is 2.237 mph, between steps but not beside one.
        XCTAssertEqual(speed(1, in: .milesPerHour).spoken, "Current, 2.24 mph")
        // 0.67 m/s is 1.4987 mph, beside the 1.5 mph step.
        XCTAssertEqual(speed(0.67, in: .milesPerHour).spoken, "Current, 1.499 mph")
        XCTAssertEqual(speed(0.67, in: .milesPerHour).value, "1.499 mph")
    }

    func testOnGridBoundsKeepTheirLabels() {
        for unit in SpeedUnit.allCases {
            for step in SportSettings.targetSpeedChoices(in: unit) {
                // Stored in m/s and read back, as the picker does.
                let bound = speed(unit.toSI(step), in: unit)
                let plain = "\(ShortNumber.text(step)) \(unit.symbol)"
                XCTAssertEqual(bound.shown, plain)
                XCTAssertEqual(bound.spoken, plain)
                XCTAssertEqual(bound.value, plain)
            }
        }
        let rates = SportSettings.targetStrokeRateChoices
        XCTAssertEqual(BoundText.spoken(58, grid: rates, symbol: "spm"), "58 spm")
        XCTAssertEqual(BoundText.value(58, grid: rates, symbol: "spm"), "58 spm")
    }

    func testNoOffGridSpokenLabelMatchesAStep() {
        // Every bound from 0.5 to 6 m/s in 0.001 m/s steps, in every unit.
        for unit in SpeedUnit.allCases {
            let grid = SportSettings.targetSpeedChoices(in: unit)
            let steps = Set(grid.map { "\(ShortNumber.text($0)) \(unit.symbol)" })
            for millis in 500...6000 {
                let display = unit.fromSI(Double(millis) / 1000)
                guard !BoundText.onGrid(display, grid) else { continue }
                let value = BoundText.value(display, grid: grid, symbol: unit.symbol)
                XCTAssertFalse(steps.contains(value), "\(millis) mm/s in \(unit.symbol) reads as \(value)")
            }
        }
    }
}
