#if DEBUG && MADEGOOD_VOYAGES  // uses Debug-only demo fixtures
    import Foundation
    import WaterKit
    import XCTest

    @testable import MadeGood

    /// Boat instruments on the iPhone (#128): the connection settings, decoding what a link
    /// delivers, the latest readings, and the feed's connect and retry cycle with a fake link.
    @MainActor
    final class InstrumentFeedTests: XCTestCase {
        private var defaults: UserDefaults!
        private let suite = "InstrumentFeedTests"

        override func setUp() async throws {
            defaults = UserDefaults(suiteName: suite)
            defaults.removePersistentDomain(forName: suite)
        }

        override func tearDown() async throws {
            defaults.removePersistentDomain(forName: suite)
        }

        private func line(_ body: String) -> String {
            "$" + body + "*" + String(format: "%02X", NMEASentence.checksum(body)) + "\r\n"
        }

        // MARK: Source

        func testSourceNeedsAHostExceptForUDP() {
            XCTAssertFalse(InstrumentSource.default.isComplete)
            XCTAssertTrue(InstrumentSource(kind: .nmeaTCP, host: " 192.168.4.1 ", port: 10110).isComplete)
            XCTAssertTrue(InstrumentSource(kind: .nmeaUDP, host: "", port: 10110).isComplete)
            XCTAssertFalse(InstrumentSource(kind: .nmeaUDP, host: "", port: 0).isComplete)
            XCTAssertTrue(InstrumentSource(kind: .signalK, host: "boat.local", port: 3000).isComplete)
            for bad in ["", "http://boat", "boat/stream", "two words", "boat?x", "bøat"] {
                XCTAssertFalse(InstrumentSource(kind: .nmeaTCP, host: bad, port: 10110).isComplete, bad)
            }
        }

        func testSignalKURLIsThisBoatsStream() {
            XCTAssertEqual(
                InstrumentSource(kind: .signalK, host: "10.10.10.1", port: 3000).signalKURL?.absoluteString,
                "ws://10.10.10.1:3000/signalk/v1/stream?subscribe=self")
            XCTAssertEqual(
                InstrumentSource(kind: .signalK, host: "fe80::1", port: 3000).signalKURL?.absoluteString,
                "ws://[fe80::1]:3000/signalk/v1/stream?subscribe=self")
            XCTAssertNil(InstrumentSource(kind: .nmeaTCP, host: "10.10.10.1", port: 3000).signalKURL)
        }

        func testSourceIsSavedOnThisIPhone() {
            let source = InstrumentSource(kind: .signalK, host: "boat.local", port: 3000)
            source.save(to: defaults)
            XCTAssertEqual(InstrumentSource.load(from: defaults), source)
            defaults.set(Data("not json".utf8), forKey: InstrumentSource.Key.source)
            XCTAssertEqual(InstrumentSource.load(from: defaults), .default)
            XCTAssertFalse(SettingsSync.storedKeys.contains(InstrumentSource.Key.source), "a boat's address isn't synced")
            XCTAssertFalse(SettingsSync.storedKeys.contains(InstrumentSource.Key.enabled))
        }

        // MARK: Stream

        func testNMEAInAnyChunksGivesItsReadings() {
            let text = line("IIMWV,045.0,R,12.0,N,A") + line("IIDPT,8.2,0.5") + "$IIMTW,18.5,C*00\r\n" + "junk\r\n"
            var whole = InstrumentStream(format: .nmea)
            let expected = whole.receive(Data(text.utf8), endsMessage: false)
            XCTAssertEqual(expected.count, 4, "wind angle and speed, depth below transducer and surface")
            XCTAssertEqual(whole.received, 2)
            XCTAssertEqual(whole.unreadable, 2, "a bad checksum and a line that isn't a sentence")
            var chunked = InstrumentStream(format: .nmea)
            let bytes = Array(text.utf8)
            var samples: [InstrumentSample] = []
            for start in stride(from: 0, to: bytes.count, by: 7) {
                samples += chunked.receive(Data(bytes[start..<min(start + 7, bytes.count)]), endsMessage: false)
            }
            XCTAssertEqual(samples, expected)
        }

        func testAUDPDatagramNeedsNoLineEnd() {
            var stream = InstrumentStream(format: .nmea)
            let datagram = line("IIHDT,092.0,T").dropLast()  // "\r\n" is one Character
            XCTAssertEqual(
                stream.receive(Data(datagram.utf8), endsMessage: true).map(\.reading), [.headingTrue(92)])
        }

        func testSignalKMessagesGiveThisBoatsReadings() {
            var stream = InstrumentStream(format: .signalK)
            let me = "vessels.urn:mrn:signalk:uuid:00000000-0000-4000-8000-000000000000"
            XCTAssertEqual(stream.receive(Data(#"{"name":"x","version":"2.0.0","self":"\#(me)"}"#.utf8), endsMessage: true), [])
            let own = #"{"context":"\#(me)","updates":[{"values":[{"path":"environment.depth.belowTransducer","value":8.2}]}]}"#
            let other = #"{"context":"vessels.urn:mrn:imo:mmsi:123456789","updates":[{"values":[{"path":"environment.depth.belowTransducer","value":3}]}]}"#
            XCTAssertEqual(stream.receive(Data(own.utf8), endsMessage: true).map(\.reading), [.depth(8.2, below: .transducer)])
            XCTAssertEqual(stream.receive(Data(other.utf8), endsMessage: true), [])
            XCTAssertEqual(stream.receive(Data("not json".utf8), endsMessage: true), [])
            XCTAssertEqual(stream.received, 3)
            XCTAssertEqual(stream.unreadable, 1)
        }

        // MARK: Readings

        func testTheLatestOfEachKindIsKept() {
            var readings = InstrumentReadings()
            let start = Date(timeIntervalSince1970: 946_728_000)
            readings.update(
                with: [
                    InstrumentSample(.depth(8, below: .transducer), source: "II"),
                    InstrumentSample(.depth(8.5, below: .surface), source: "II"),
                    InstrumentSample(.engineRevolutions(engine: "0", 24), source: "II"),
                    InstrumentSample(.engineRevolutions(engine: "1", 25), source: "II"),
                    InstrumentSample(.apparentWindAngle(40), source: "II"),
                ], at: start)
            readings.update(with: [InstrumentSample(.depth(7, below: .transducer), source: "SD")], at: start + 5)
            XCTAssertEqual(readings.entries.count, 5)
            XCTAssertEqual(readings.entries[.depth(.transducer)]?.reading, .depth(7, below: .transducer))
            XCTAssertEqual(readings.entries[.depth(.transducer)]?.source, "SD")
            XCTAssertEqual(
                readings.sorted.map(\.key),
                [.apparentWindAngle, .depth(.surface), .depth(.transducer), .engine("0"), .engine("1")])
            let wind = readings.entries[.apparentWindAngle]!
            XCTAssertTrue(readings.isFresh(wind, at: start + 10))
            XCTAssertFalse(readings.isFresh(wind, at: start + 11))
        }

        func testReadingsShowInSailorsUnits() {
            XCTAssertEqual(InstrumentDisplay.value(.apparentWindSpeed(12 * InstrumentDisplay.knot)), "12.0 kn")
            XCTAssertEqual(InstrumentDisplay.value(.apparentWindAngle(-35)), "35° port")
            XCTAssertEqual(InstrumentDisplay.value(.trueWindAngle(120)), "120° stbd")
            XCTAssertEqual(InstrumentDisplay.value(.headingTrue(5)), "005°T")
            XCTAssertEqual(InstrumentDisplay.value(.headingMagnetic(359.6)), "000°M")
            XCTAssertEqual(InstrumentDisplay.value(.magneticVariation(-2)), "2.0° W")
            XCTAssertEqual(InstrumentDisplay.value(.depth(8.24, below: .keel)), "8.2 m")
            XCTAssertEqual(InstrumentDisplay.value(.airPressure(101_330)), "1,013.3 hPa")
            XCTAssertEqual(InstrumentDisplay.value(.engineRevolutions(engine: "0", 24.5)), "1,470 rpm")
            XCTAssertEqual(InstrumentDisplay.value(.position(latitude: 10.5, longitude: -30.25)), "10°30.000′ N 30°15.000′ W")
            XCTAssertEqual(InstrumentDisplay.value(.time(946_728_000)), "2000-01-01 12:00:00 UTC")
            XCTAssertEqual(InstrumentDisplay.title(.depth(.keel)), "Depth below keel")
        }

        // MARK: Glance

        func testTheGlanceShowsFreshReadingsSailorsWatch() {
            let start = Date(timeIntervalSince1970: 946_728_000)
            var readings = InstrumentReadings()
            readings.update(
                with: [
                    InstrumentSample(.apparentWindAngle(-40), source: "II"),
                    InstrumentSample(.apparentWindSpeed(6), source: "II"),
                    InstrumentSample(.windDirection(270), source: "II"),
                    InstrumentSample(.windSpeedOverGround(5), source: "II"),
                    InstrumentSample(.depth(9, below: .surface), source: "II"),
                    InstrumentSample(.depth(8.5, below: .transducer), source: "II"),
                    InstrumentSample(.speedThroughWater(3), source: "II"),
                    InstrumentSample(.headingMagnetic(93), source: "HC"),
                    InstrumentSample(.waterTemperature(18.46), source: "II"),
                    InstrumentSample(.engineRevolutions(engine: "0", 24), source: "II"),
                ], at: start)
            let speed = { (metresPerSecond: Double) in "\(Int(metresPerSecond)) m/s" }
            let glance = InstrumentGlance(readings, at: start + 5, speed: speed)
            XCTAssertEqual(glance.items.map(\.id), ["apparentWind", "trueWind", "depth", "speedThroughWater", "heading", "waterTemperature"])
            XCTAssertEqual(glance.items.map(\.title), ["Apparent wind", "Wind over ground", "Depth", "Boat speed", "Heading", "Water"])
            XCTAssertEqual(glance.items.map(\.value), ["40° port · 6 m/s", "270°T · 5 m/s", "8.5 m", "3 m/s", "093°M", "18.5 °C"])

            // Under the keel and true wind over the rest, when the instruments send them.
            readings.update(
                with: [
                    InstrumentSample(.depth(6.5, below: .keel), source: "II"),
                    InstrumentSample(.trueWindAngle(-60), source: "II"),
                    InstrumentSample(.trueWindSpeed(5), source: "II"),
                    InstrumentSample(.headingTrue(91), source: "II"),
                ], at: start + 8)
            let preferred = InstrumentGlance(readings, at: start + 9, speed: speed).items
            XCTAssertEqual(preferred.first { $0.id == "depth" }, .init(id: "depth", title: "Depth under keel", value: "6.5 m"))
            XCTAssertEqual(preferred.first { $0.id == "trueWind" }?.value, "60° port · 5 m/s")
            XCTAssertEqual(preferred.first { $0.id == "heading" }?.value, "091°T")

            // Readings that went quiet go; only the newer ones stay.
            XCTAssertEqual(InstrumentGlance(readings, at: start + 15, speed: speed).items.map(\.id), ["trueWind", "depth", "heading"])
            XCTAssertEqual(InstrumentGlance(readings, at: start + 60, speed: speed).items, [])
        }

        func testTheGlanceKeepsACompleteWindPairOverHalfOfTheOther() {
            let start = Date(timeIntervalSince1970: 946_728_000)
            var readings = InstrumentReadings()
            let speed = { (metresPerSecond: Double) in "\(Int(metresPerSecond)) m/s" }
            readings.update(with: [InstrumentSample(.trueWindSpeed(5), source: "II")], at: start)
            readings.update(
                with: [
                    InstrumentSample(.trueWindAngle(-60), source: "II"),
                    InstrumentSample(.windDirection(270), source: "II"),
                    InstrumentSample(.windSpeedOverGround(6), source: "II"),
                ], at: start + 8)
            // The true wind speed has gone quiet: the whole wind over ground beats an angle alone.
            let wind = InstrumentGlance(readings, at: start + 12, speed: speed).items.first { $0.id == "trueWind" }
            XCTAssertEqual(wind, .init(id: "trueWind", title: "Wind over ground", value: "270°T · 6 m/s"))
            // Half of each: true wind's half shows.
            readings.update(with: [InstrumentSample(.trueWindAngle(-60), source: "II")], at: start + 20)
            let half = InstrumentGlance(readings, at: start + 20, speed: speed).items.first { $0.id == "trueWind" }
            XCTAssertEqual(half, .init(id: "trueWind", title: "True wind", value: "60° port"))
        }

        func testTheInstrumentClockCountsElapsedTimeNotTheWallClock() {
            let launch = ContinuousClock.now
            let clock = InstrumentClock(start: Date(timeIntervalSince1970: 946_728_000), at: launch)
            XCTAssertEqual(clock.date(at: launch), Date(timeIntervalSince1970: 946_728_000))
            XCTAssertEqual(
                clock.date(at: launch + .milliseconds(12_500)).timeIntervalSince1970, 946_728_012.5, accuracy: 1e-6)
            // Ages measured on it only grow, whatever the iPhone's clock is set to meanwhile.
            let first = InstrumentClock.now()
            XCTAssertGreaterThanOrEqual(InstrumentClock.now(), first)
        }

        func testReadingsFromBeforeTheClockWentBackAreNotFresh() {
            let start = Date(timeIntervalSince1970: 946_728_000)
            var readings = InstrumentReadings()
            readings.update(with: [InstrumentSample(.depth(8.5, below: .transducer), source: "II")], at: start)
            let entry = readings.entries[.depth(.transducer)]!
            XCTAssertTrue(readings.isFresh(entry, at: start))
            // A screen's clock can lag what just arrived by a tick.
            XCTAssertTrue(readings.isFresh(entry, at: start - 1))
            // Set back two minutes: the reading's age is unknown, so it is not shown as current.
            XCTAssertFalse(readings.isFresh(entry, at: start - 120))
            XCTAssertEqual(InstrumentGlance(readings, at: start - 120, speed: { "\($0)" }).items, [])
        }

        // MARK: Feed

        private final class FakeLink: InstrumentLink, @unchecked Sendable {
            var handler: (@Sendable (InstrumentLinkEvent) -> Void)?
            var cancelled = false
            func start(_ handler: @escaping @Sendable (InstrumentLinkEvent) -> Void) { self.handler = handler }
            func cancel() { cancelled = true }
        }

        /// Lets events the links delivered reach the feed on the main queue.
        private func settle() async {
            await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        }

        func testTheFeedConnectsReadsAndRetries() async {
            var links: [FakeLink] = []
            var sources: [InstrumentSource] = []
            var now = Date(timeIntervalSince1970: 946_728_000)
            let feed = InstrumentFeed(
                defaults: defaults,
                makeLink: { source in
                    sources.append(source)
                    let link = FakeLink()
                    links.append(link)
                    return link
                }, now: { now })
            XCTAssertEqual(feed.status, .off)

            // On without an address: nothing to connect to.
            feed.update(source: .default, enabled: true)
            XCTAssertEqual(feed.status, .incomplete)
            XCTAssertTrue(links.isEmpty)

            let source = InstrumentSource(kind: .nmeaTCP, host: "192.168.4.1", port: 10110)
            feed.update(source: source, enabled: true)
            XCTAssertEqual(feed.status, .connecting)
            XCTAssertEqual(sources, [source])
            XCTAssertTrue(defaults.bool(forKey: InstrumentSource.Key.enabled))
            XCTAssertEqual(InstrumentSource.load(from: defaults), source)

            links[0].handler?(.ready)
            links[0].handler?(.data(Data(line("IIDPT,8.2,0").utf8), endsMessage: false))
            await settle()
            XCTAssertEqual(feed.status, .ready)
            XCTAssertEqual(feed.readings.entries[.depth(.transducer)]?.reading, .depth(8.2, below: .transducer))
            XCTAssertEqual(feed.received, 1)
            XCTAssertEqual(feed.lastData, now)

            // A failure waits 1 s, then 2, 4...
            links[0].handler?(.failed(.closed))
            await settle()
            XCTAssertEqual(feed.status, .retrying(.closed, at: now + 1))
            XCTAssertEqual(feed.readings.entries.count, 1, "the last readings stay, shown as old")
            feed.resume()
            XCTAssertEqual(links.count, 2, "coming back to the app retries at once")
            links[1].handler?(.failed(.localNetworkDenied))
            await settle()
            XCTAssertEqual(feed.status, .retrying(.localNetworkDenied, at: now + 2))

            // A replaced link's events are ignored.
            now += 60
            feed.resume()
            links[1].handler?(.data(Data(line("IIDPT,1.0,0").utf8), endsMessage: false))
            await settle()
            XCTAssertEqual(feed.readings.entries[.depth(.transducer)]?.reading, .depth(8.2, below: .transducer))

            // Off: the link stops and the readings go.
            feed.update(source: source, enabled: false)
            XCTAssertTrue(links[2].cancelled)
            XCTAssertEqual(feed.status, .off)
            XCTAssertTrue(feed.readings.entries.isEmpty)
            XCTAssertFalse(defaults.bool(forKey: InstrumentSource.Key.enabled))
        }

        func testAnotherSourceStartsAfresh() async {
            var links: [FakeLink] = []
            let feed = InstrumentFeed(
                defaults: defaults,
                makeLink: { _ in
                    let link = FakeLink()
                    links.append(link)
                    return link
                })
            feed.update(source: InstrumentSource(kind: .nmeaUDP, host: "", port: 10110), enabled: true)
            links[0].handler?(.data(Data(line("IIHDT,092.0,T").utf8), endsMessage: true))
            await settle()
            XCTAssertEqual(feed.readings.entries.count, 1)
            XCTAssertNotNil(feed.lastData)
            XCTAssertEqual(feed.received, 1)
            feed.update(source: InstrumentSource(kind: .signalK, host: "boat.local", port: 3000), enabled: true)
            XCTAssertTrue(links[0].cancelled)
            XCTAssertTrue(feed.readings.entries.isEmpty)
            XCTAssertNil(feed.lastData, "the new source hasn't sent anything yet")
            XCTAssertEqual(feed.received, 0)
            XCTAssertEqual(feed.unreadable, 0)
            XCTAssertEqual(links.count, 2)
            // A Signal K link's messages are read as Signal K.
            let delta = #"{"updates":[{"values":[{"path":"navigation.headingTrue","value":1.5707963267948966}]}]}"#
            links[1].handler?(.data(Data(delta.utf8), endsMessage: true))
            await settle()
            guard case .headingTrue(let heading)? = feed.readings.entries[.headingTrue]?.reading else {
                return XCTFail("no heading")
            }
            XCTAssertEqual(heading, 90, accuracy: 1e-9)
        }

        func testTheLocalNetworkPromptMentionsInstruments() {
            let text = Bundle.main.object(forInfoDictionaryKey: "NSLocalNetworkUsageDescription") as? String ?? ""
            XCTAssertTrue(text.contains("boat’s instruments"), text)
            XCTAssertTrue(text.contains("Nearby Devices"), text)
        }

        func testRetriesBackOffToHalfAMinute() {
            XCTAssertEqual((1...7).map(InstrumentFeed.retryDelay(afterFailures:)), [1, 2, 4, 8, 16, 30, 30])
        }

        func testTheDemoSendsReadableInstruments() {
            var stream = InstrumentStream(format: .nmea)
            let samples = stream.receive(Data(DemoInstrumentLink.sentences(tick: 3).utf8), endsMessage: false)
            XCTAssertEqual(stream.unreadable, 0)
            XCTAssertGreaterThan(samples.count, 8)
        }
    }
#endif
