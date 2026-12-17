#if MADEGOOD_VOYAGES
    import WaterKit
    import XCTest

    @testable import MadeGood

    /// The route library's export file names and import messages (#377).
    final class RouteLibraryTests: XCTestCase {
        func testFileNameKeepsLettersDigitsSpacesAndDashes() {
            XCTAssertEqual(RouteLibrary.fileName(for: "Harbor run 2"), "Harbor run 2")
            XCTAssertEqual(RouteLibrary.fileName(for: "../etc/passwd"), "---etc-passwd")
            XCTAssertEqual(RouteLibrary.fileName(for: "A/B:C"), "A-B-C")
        }

        func testFileNameFallsBackAndIsShort() {
            XCTAssertEqual(RouteLibrary.fileName(for: ""), "Route")
            XCTAssertEqual(RouteLibrary.fileName(for: "   "), "Route")
            XCTAssertEqual(RouteLibrary.fileName(for: String(repeating: "x", count: 200)).count, 60)
        }

        func testEveryImportFailureHasAMessage() {
            let failures: [GPXRouteReader.Failure] = [
                .tooLarge, .encoding, .documentType, .notGPX, .tooManyPoints, .invalidPosition, .empty,
            ]
            for failure in failures {
                XCTAssertFalse(RouteLibrary.message(for: failure).isEmpty, "\(failure)")
            }
        }
    }
#endif
