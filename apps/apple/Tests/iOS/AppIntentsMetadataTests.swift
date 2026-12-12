import XCTest

/// App Store Connect rejects an upload whose App Intents metadata (titles, descriptions,
/// parameter and display names, App Shortcut phrases) names an Apple device: build
/// 20261212.22425 failed ITMS-90626 because an intent description said "this iPhone". The
/// metadata is extracted from string literals in the files that import AppIntents, so no
/// string literal there may name one.
final class AppIntentsMetadataTests: XCTestCase {
    /// The app's sources, from this file's path: Tests/iOS/ → apps/apple.
    private static let appleRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static var deviceNames: Regex<AnyRegexOutput> {
        try! Regex(#"(?i)\b(iphone|ipad|ipod|apple\s*watch|airpods|macbook|imac|apple\s*tv|vision\s*pro)\b"#)
    }

    func testNoAppIntentsStringNamesAnAppleDevice() throws {
        var scanned = 0
        for folder in ["App", "Shared", "Watch", "Widgets", "WatchWidgets", "Integrations"] {
            let url = Self.appleRoot.appendingPathComponent(folder)
            guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)
            else { continue }
            for case let file as URL in walker where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                guard text.contains("import AppIntents") else { continue }
                scanned += 1
                for (line, literal) in Self.stringLiterals(in: text)
                where literal.firstMatch(of: Self.deviceNames) != nil {
                    XCTFail("\(file.lastPathComponent):\(line) names an Apple device: \"\(literal)\"")
                }
            }
        }
        XCTAssertGreaterThan(scanned, 0, "no App Intents sources found under \(Self.appleRoot.path)")
    }

    func testTheScanCatchesTheRejectedDescription() {
        let rejected = #"static let description = IntentDescription("From History on this iPhone.")"#
        let literals = Self.stringLiterals(in: rejected).map(\.1)
        XCTAssertEqual(literals, ["From History on this iPhone."])
        XCTAssertNotNil(literals[0].firstMatch(of: Self.deviceNames))
        XCTAssertNil("stopwatch".firstMatch(of: Self.deviceNames))
        XCTAssertNil("anchorWatch.watchdog".firstMatch(of: Self.deviceNames))
    }

    /// The string literals on each line, with comments skipped. Single-line literals only:
    /// the intents sources use no multi-line ones.
    private static func stringLiterals(in text: String) -> [(Int, String)] {
        var found: [(Int, String)] = []
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let code = line.trimmingCharacters(in: .whitespaces)
            if code.hasPrefix("//") { continue }
            var inString = false
            var escaped = false
            var current = ""
            var previous: Character = " "
            for character in line {
                if inString {
                    if escaped {
                        escaped = false
                        current.append(character)
                    } else if character == "\\" {
                        escaped = true
                        current.append(character)
                    } else if character == "\"" {
                        inString = false
                        found.append((index + 1, current))
                        current = ""
                    } else {
                        current.append(character)
                    }
                } else if character == "\"" {
                    inString = true
                } else if character == "/" && previous == "/" {
                    break
                }
                previous = character
            }
        }
        return found
    }
}
