import Foundation
import Testing

@testable import WaterKit

@Suite struct MagneticDeclinationTests {
    static func resource(_ name: String) throws -> String {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Resources"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// NOAA's WMM2025 test values (WMM2025_TestValues.txt from the coefficient download):
    /// decimal year, height (km), latitude, longitude, D, I, H, X, Y, Z, F, ...
    static func testValues() throws -> [[Double]] {
        try resource("wmm2025-test-values.txt").split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("#") }
            .map { line in line.split(separator: " ").compactMap { Double($0) } }
    }

    @Test func matchesEveryPublishedTestValue() throws {
        let rows = try Self.testValues()
        try #require(rows.count == 100)
        for row in rows {
            let (year, heightKm, latitude, longitude) = (row[0], row[1], row[2], row[3])
            let context = "\(year) \(heightKm) km \(latitude), \(longitude)"
            let result = try #require(
                MagneticDeclination.declination(
                    latitude: latitude, longitude: longitude, height: heightKm * 1000, decimalYear: year),
                "\(context)")
            // The file gives D to 0.01° and the field to 1e-6 nT.
            #expect(abs(result.degrees - row[4]) <= 0.005 + 1e-9, "\(context): D \(result.degrees), expected \(row[4])")
            #expect(abs(result.horizontalIntensity - row[6]) < 1e-3, "\(context): H \(result.horizontalIntensity)")
            let expectedD = atan2(row[8], row[7]) * 180 / .pi
            #expect(abs(result.degrees - expectedD) < 1e-5, "\(context): D \(result.degrees), from X and Y \(expectedD)")
            let field = try #require(
                MagneticDeclination.field(
                    latitude: latitude, longitude: longitude, height: heightKm * 1000, decimalYear: year))
            #expect(abs(field.x - row[7]) < 1e-3, "\(context): X \(field.x), expected \(row[7])")
            #expect(abs(field.y - row[8]) < 1e-3, "\(context): Y \(field.y), expected \(row[8])")
            #expect(abs(field.z - row[9]) < 1e-3, "\(context): Z \(field.z), expected \(row[9])")
        }
    }

    /// The table in WMM2025.swift is NOAA's file, unchanged.
    @Test func theCoefficientTableIsTheModelFile() throws {
        let lines = try Self.resource("WMM2025.COF").split(whereSeparator: \.isNewline)
        let header = lines[0].split(separator: " ")
        #expect(Double(header[0]) == MagneticDeclination.model.epoch)
        #expect(header[1] == "WMM-2025" && MagneticDeclination.model.name == "WMM-2025")
        let rows = lines.dropFirst().map { $0.split(separator: " ") }.filter { $0.count == 6 }
        #expect(rows.count == MagneticDeclination.model.coefficients.count)
        #expect(rows.count == 90)
        for (row, coefficient) in zip(rows, MagneticDeclination.model.coefficients) {
            let values = row.compactMap { Double($0) }
            #expect(
                values == [
                    Double(coefficient.n), Double(coefficient.m), coefficient.g, coefficient.h, coefficient.gDot,
                    coefficient.hDot,
                ])
        }
    }

    @Test func onlyWithinTheModelsDates() {
        #expect(MagneticDeclination.declination(latitude: 50, longitude: -4, decimalYear: 2024.999) == nil)
        #expect(MagneticDeclination.declination(latitude: 50, longitude: -4, decimalYear: 2025) != nil)
        #expect(MagneticDeclination.declination(latitude: 50, longitude: -4, decimalYear: 2029.999) != nil)
        #expect(MagneticDeclination.declination(latitude: 50, longitude: -4, decimalYear: 2030) == nil)
        #expect(MagneticDeclination.declination(latitude: 50, longitude: -4, decimalYear: .nan) == nil)
    }

    @Test func nilAtAPoleOrForInvalidInput() {
        #expect(MagneticDeclination.declination(latitude: 90, longitude: 0, decimalYear: 2026) == nil)
        #expect(MagneticDeclination.declination(latitude: -90, longitude: 0, decimalYear: 2026) == nil)
        #expect(MagneticDeclination.declination(latitude: 91, longitude: 0, decimalYear: 2026) == nil)
        #expect(MagneticDeclination.declination(latitude: .nan, longitude: 0, decimalYear: 2026) == nil)
        #expect(MagneticDeclination.declination(latitude: 10, longitude: 0, height: .infinity, decimalYear: 2026) == nil)
        // Close to a pole is still defined.
        #expect(MagneticDeclination.declination(latitude: 89.9, longitude: 0, decimalYear: 2026) != nil)
    }

    @Test func zonesFollowTheHorizontalField() throws {
        // From the test values: H 906.9 nT, 2302.4 nT and 24300.8 nT.
        let blackout = try #require(
            MagneticDeclination.declination(latitude: 87, longitude: -154, height: 50_000, decimalYear: 2029))
        #expect(blackout.zone == .blackout)
        let caution = try #require(
            MagneticDeclination.declination(latitude: 82, longitude: 87, height: 54_000, decimalYear: 2025))
        #expect(caution.zone == .caution)
        let normal = try #require(
            MagneticDeclination.declination(latitude: 43, longitude: 93, height: 65_000, decimalYear: 2025))
        #expect(normal.zone == .normal && normal.model == "WMM-2025")
    }

    @Test func decimalYearsAreUTC() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
        }
        #expect(MagneticDeclination.decimalYear(date(2026, 1, 1)) == 2026)
        // 2026 has 365 days: halfway is noon on 2 July.
        #expect(abs(MagneticDeclination.decimalYear(date(2026, 7, 2, 12)) - 2026.5) < 1e-12)
        // 2028 has 366: halfway is midnight starting 2 July.
        #expect(abs(MagneticDeclination.decimalYear(date(2028, 7, 2)) - 2028.5) < 1e-12)
        let viaDate = MagneticDeclination.declination(latitude: 50, longitude: -4, date: date(2026, 7, 2, 12))
        #expect(viaDate == MagneticDeclination.declination(latitude: 50, longitude: -4, decimalYear: 2026.5))
    }

    @Test func convertsBetweenTrueAndMagnetic() {
        // 10° east: a true course of 5° is 355° magnetic.
        #expect(MagneticDeclination.magnetic(fromTrue: 5, declination: 10) == 355)
        #expect(MagneticDeclination.trueBearing(fromMagnetic: 355, declination: 10) == 5)
        // 12° west.
        #expect(MagneticDeclination.magnetic(fromTrue: 350, declination: -12) == 2)
        #expect(MagneticDeclination.trueBearing(fromMagnetic: 2, declination: -12) == 350)
    }
}
