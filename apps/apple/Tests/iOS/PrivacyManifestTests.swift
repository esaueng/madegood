import XCTest

@testable import MadeGood

/// The shipped app's privacy declarations (docs/app-store.md): the privacy manifest, the
/// permission strings and the privacy policy link.
final class PrivacyManifestTests: XCTestCase {
    private func manifest(in bundle: Bundle) throws -> [String: Any] {
        let url = try XCTUnwrap(bundle.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    func testManifestDeclaresNoTrackingAndTheRequiredReasonAPIsInUse() throws {
        let plist = try manifest(in: .main)
        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false)
        XCTAssertEqual((plist["NSPrivacyTrackingDomains"] as? [String])?.isEmpty, true)
        let accessed = try XCTUnwrap(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        var reasons: [String: [String]] = [:]
        for entry in accessed {
            reasons[try XCTUnwrap(entry["NSPrivacyAccessedAPIType"] as? String)] =
                entry["NSPrivacyAccessedAPITypeReasons"] as? [String]
        }
        XCTAssertEqual(
            reasons,
            [
                // Settings and preferences (UserDefaults, @AppStorage).
                "NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1"],
                // ProcessInfo.systemUptime. 35F9.1: elapsed time that stays on the device (session
                // timer, man-overboard age, live stroke rate). 8FFB.1: absolute timestamps
                // calculated from it (motion samples and clock anchors on the session's
                // monotonic clock), which leave the device with a recording; the boot-time
                // reading itself never does (raw recording v2, docs/formats.md, #87).
                "NSPrivacyAccessedAPICategorySystemBootTime": ["35F9.1", "8FFB.1"],
                // Modification dates of the app's own recording files (RawSessionReader.revision).
                "NSPrivacyAccessedAPICategoryFileTimestamp": ["C617.1"],
            ])
    }

    /// Nothing reaches the developer: no MadeGood server, accounts or uploads (#336). Data
    /// sent to Apple (WeatherKit, Maps, Health) is Apple's to disclose, and files the user
    /// shares go where the user sends them.
    func testManifestsDeclareNoCollectedData() throws {
        for bundle in [Bundle.main, try watchAppBundle()] {
            let plist = try manifest(in: bundle)
            let collected = try XCTUnwrap(plist["NSPrivacyCollectedDataTypes"] as? [Any], bundle.bundlePath)
            XCTAssertTrue(collected.isEmpty, bundle.bundlePath)
        }
    }

    /// The watch app embedded in the iPhone app (Watch/MadeGoodWatch.app).
    private func watchAppBundle() throws -> Bundle {
        let url = Bundle.main.bundleURL.appending(path: "Watch/MadeGoodWatch.app")
        return try XCTUnwrap(Bundle(url: url), "the watch app is embedded in the iPhone app")
    }

    func testPermissionStringsDescribeWhatTheAppDoes() {
        let info = Bundle.main.infoDictionary ?? [:]
        let saving = info["NSHealthUpdateUsageDescription"] as? String
        XCTAssertTrue(saving?.contains("saves your sessions to Health") == true)
        XCTAssertFalse(saving?.contains("turn on") == true, "Save to Health starts on for most sports")
        XCTAssertTrue((info["NSHealthShareUsageDescription"] as? String)?.contains("heart rate") == true)
        let motion = info["NSMotionUsageDescription"] as? String
        XCTAssertTrue(motion?.contains("paddle strokes") == true)
        XCTAssertFalse(motion?.contains("maneuver") == true, "maneuvers come from GPS, not motion")
        XCTAssertNil(info["NSLocationAlwaysAndWhenInUseUsageDescription"], "the app never asks for Always")
        XCTAssertNil(info["NSUserTrackingUsageDescription"])
    }

    func testPrivacyPolicyLinkPointsAtTheSite() throws {
        let url = try XCTUnwrap(AppInfo.privacyPolicyURL)
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.lastPathComponent, "privacy")
        // The site lives on its custom domain (docs/site.md), not a workers.dev address. A
        // fork sets its own site in Local.xcconfig.
        let host = try XCTUnwrap(url.host())
        XCTAssertFalse(host.hasSuffix(".workers.dev"), "privacy link points at \(host)")
    }

    /// The app has no server to talk to (#336): no API address in the build.
    func testBuildNamesNoAPIServer() {
        XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: "MadeGoodAPIURL"))
    }
}
