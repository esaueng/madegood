import Foundation
import Testing

@testable import WaterKit

@Suite struct VoyageLogTests {
    // MARK: Model

    @Test func entryRoundTripsThroughJSON() throws {
        let entry = VoyageLogEntry(
            time: 1_000,
            position: VoyagePosition(
                timestamp: 990, latitude: 0.25, longitude: -0.5, horizontalAccuracy: 5, speed: 3, course: 90),
            text: "Shook out a reef",
            transcript: "wind force 5 southwest, barometer 1012",
            fields: VoyageLogFields(
                windSpeed: VoyageLogUnits.beaufortMidpoint(5), windBeaufort: 5, windDirection: 225,
                barometer: 101_200, sails: "main and jib", reefs: 1, engineOn: false, course: 180, speed: 3,
                seaState: .moderate),
            unconfirmed: [.windSpeed, .barometer, .note])
        let data = try JSONEncoder().encode(entry)
        #expect(try JSONDecoder().decode(VoyageLogEntry.self, from: data) == entry)
        // The unconfirmed fields encode in a stable order.
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["unconfirmed"] as? [String] == ["barometer", "note", "windSpeed"])
    }

    @Test func typedEntryOmitsEmptyOptionalFields() throws {
        let entry = VoyageLogEntry(time: 1_000, text: "Anchored")
        let data = try JSONEncoder().encode(entry)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["id", "time", "text", "fields"])
        #expect((object["fields"] as? [String: Any])?.isEmpty == true)
        #expect(try JSONDecoder().decode(VoyageLogEntry.self, from: data) == entry)
        #expect(!entry.isEmpty)
        #expect(VoyageLogEntry(time: 1_000, text: "  ").isEmpty)
    }

    // MARK: Store

    @Test func readsAVersion1LibraryWithoutLogs() throws {
        let folder = try TempFolder()
        let voyageID = UUID()
        let legID = UUID()
        let index = """
            {"version":1,"voyages":[{"id":"\(voyageID.uuidString)","name":"Synthetic passage",\
            "legs":[{"id":"\(legID.uuidString)","startedAt":100,"endedAt":200}]}]}
            """
        try Data(index.utf8).write(to: folder.url.appendingPathComponent("index.json"))

        var store = try VoyageStore(root: folder.url)
        #expect(store.voyages.count == 1)
        #expect(store.voyages[0].log.isEmpty)
        #expect(store.voyages[0].legs.map(\.id) == [legID])

        // Changes without log entries keep the library readable by older builds.
        try store.createVoyage(named: "Another passage")
        #expect(try indexVersion(in: folder) == 1)

        try store.addLogEntry(VoyageLogEntry(time: 150, text: "Reefed"), to: voyageID)
        #expect(try indexVersion(in: folder) == 2)
        let reopened = try VoyageStore(root: folder.url)
        #expect(reopened.voyages.first { $0.id == voyageID }?.log.map(\.text) == ["Reefed"])
        #expect(reopened.voyages.first { $0.id == voyageID }?.legs.map(\.id) == [legID])
    }

    @Test func rejectsANewerLibrary() throws {
        let folder = try TempFolder()
        try Data(#"{"version":3,"voyages":[]}"#.utf8).write(to: folder.url.appendingPathComponent("index.json"))
        #expect(throws: VoyageStore.StoreError.unsupportedVersion) { try VoyageStore(root: folder.url) }
    }

    @Test func keepsTheLogInTimeOrderAndTheTranscriptOnEdit() throws {
        let folder = try TempFolder()
        var store = try VoyageStore(root: folder.url)
        let voyage = try store.createVoyage(named: "Synthetic passage")
        let spoken = VoyageLogEntry(time: 300, transcript: "engine on")
        try store.addLogEntry(spoken, to: voyage.id)
        try store.addLogEntry(VoyageLogEntry(time: 100, text: "Left the dock"), to: voyage.id)
        try store.addLogEntry(VoyageLogEntry(time: 200, text: "Main up"), to: voyage.id)
        #expect(store.voyages[0].log.map(\.time) == [100, 200, 300])

        var edited = spoken
        edited.time = 50
        edited.fields.engineOn = true
        edited.transcript = "changed"
        try store.updateLogEntry(edited, in: voyage.id)
        let log = try VoyageStore(root: folder.url).voyages[0].log
        #expect(log.map(\.time) == [50, 100, 200])
        #expect(log[0].transcript == "engine on")
        #expect(log[0].fields.engineOn == true)

        try store.deleteLogEntry(spoken.id, in: voyage.id)
        #expect(store.voyages[0].log.map(\.time) == [100, 200])
        #expect(throws: VoyageStore.StoreError.unknownLogEntry) { try store.deleteLogEntry(spoken.id, in: voyage.id) }
        #expect(throws: VoyageStore.StoreError.emptyLogEntry) {
            try store.addLogEntry(VoyageLogEntry(time: 400), to: voyage.id)
        }
        #expect(throws: VoyageStore.StoreError.unknownVoyage) {
            try store.addLogEntry(VoyageLogEntry(time: 400, text: "x"), to: UUID())
        }

        // Deleting the last entry writes version 1 again.
        try store.deleteLogEntry(log[1].id, in: voyage.id)
        try store.deleteLogEntry(log[2].id, in: voyage.id)
        #expect(try indexVersion(in: folder) == 1)
    }

    @Test func logEntriesDoNotDisturbAnActiveLeg() throws {
        let folder = try TempFolder()
        var store = try VoyageStore(root: folder.url)
        let voyage = try store.createVoyage(named: "Synthetic passage")
        let leg = try store.startLeg(in: voyage.id, at: 100)
        try store.record(
            VoyagePosition(timestamp: 101, latitude: 0, longitude: 0, horizontalAccuracy: 5, speed: 3, course: 90))
        try store.addLogEntry(VoyageLogEntry(time: 105, text: "Reefed"), to: voyage.id)
        #expect(store.activeLeg?.id == leg.id)
        try store.record(
            VoyagePosition(timestamp: 130, latitude: 0, longitude: 0.001, horizontalAccuracy: 5, speed: 3, course: 90))
        #expect(try store.track(for: leg).count == 2)
    }

    // MARK: Units

    @Test func readsSpeedsWithExplicitUnits() throws {
        let knot = 1852.0 / 3600
        #expect(try #require(VoyageLogUnits.windSpeed("15 knots")).speed.isClose(to: 15 * knot))
        #expect(try #require(VoyageLogUnits.windSpeed("wind 15kts southwest")).speed.isClose(to: 15 * knot))
        #expect(try #require(VoyageLogUnits.windSpeed("fifteen knots")).speed.isClose(to: 15 * knot))
        #expect(try #require(VoyageLogUnits.windSpeed("twenty-five knots")).speed.isClose(to: 25 * knot))
        #expect(try #require(VoyageLogUnits.windSpeed("8 m/s")).speed.isClose(to: 8))
        #expect(try #require(VoyageLogUnits.windSpeed("8 meters per second")).speed.isClose(to: 8))
        #expect(try #require(VoyageLogUnits.windSpeed("36 km/h")).speed.isClose(to: 10))
        #expect(try #require(VoyageLogUnits.windSpeed("36 kph")).speed.isClose(to: 10))
        #expect(try #require(VoyageLogUnits.windSpeed("10 mph")).speed.isClose(to: 4.4704))
        #expect(try #require(VoyageLogUnits.speed("6.5 knots")).isClose(to: 6.5 * knot))
        #expect(try #require(VoyageLogUnits.speed("seven point five knots")).isClose(to: 7.5 * knot))
        // A wind direction in degrees does not count as a second speed.
        #expect(try #require(VoyageLogUnits.windSpeed("220 true at 15 knots")).speed.isClose(to: 15 * knot))
    }

    @Test(arguments: [
        "15", "wind 15", "15 to 20 knots", "15 knots gusting 25", "knots", "", "15 knots 20 knots", "200 knots",
    ])
    func leavesAmbiguousWindSpeedsEmpty(words: String) {
        #expect(VoyageLogUnits.windSpeed(words) == nil)
    }

    @Test func convertsBeaufortToAnApproximateMidpoint() throws {
        let force5 = try #require(VoyageLogUnits.windSpeed("force 5"))
        #expect(force5.beaufort == 5)
        #expect(force5.speed.isClose(to: 9.35))
        #expect(VoyageLogUnits.windSpeed("F5")?.beaufort == 5)
        #expect(VoyageLogUnits.windSpeed("Beaufort six")?.beaufort == 6)
        #expect(VoyageLogUnits.windSpeed("4 Beaufort")?.beaufort == 4)
        #expect(try #require(VoyageLogUnits.windSpeed("force 12")).speed.isClose(to: 32.7))
        #expect(try #require(VoyageLogUnits.windSpeed("force 0")).speed.isClose(to: 0.1))
        #expect(VoyageLogUnits.windSpeed("force 13") == nil)
        #expect(VoyageLogUnits.windSpeed("force 4 to 5") == nil)
        #expect(VoyageLogUnits.speed("force 4") == nil)
    }

    @Test func readsTrueAndCompassDirections() {
        #expect(VoyageLogUnits.direction("southwest") == 225)
        #expect(VoyageLogUnits.direction("south west") == 225)
        #expect(VoyageLogUnits.direction("South-West") == 225)
        #expect(VoyageLogUnits.direction("SW") == 225)
        #expect(VoyageLogUnits.direction("southwesterly") == 225)
        #expect(VoyageLogUnits.direction("from the north northeast") == 22.5)
        #expect(VoyageLogUnits.direction("NNW") == 337.5)
        #expect(VoyageLogUnits.direction("a northerly") == 0)
        #expect(VoyageLogUnits.direction("220 true") == 220)
        #expect(VoyageLogUnits.direction("220°T") == 220)
        #expect(VoyageLogUnits.direction("220 degrees true") == 220)
        #expect(VoyageLogUnits.direction("two seven zero true") == 270)
        #expect(VoyageLogUnits.direction("360 T") == 0)
        #expect(VoyageLogUnits.direction("wind 15 knots southwest") == 225)
    }

    @Test(arguments: [
        "220", "220 degrees", "220 magnetic", "220M", "270 compass", "southwest backing south", "north south",
        "400 true", "heading",
    ])
    func leavesAmbiguousDirectionsEmpty(words: String) {
        #expect(VoyageLogUnits.direction(words) == nil)
    }

    @Test func readsPressureInPascals() throws {
        #expect(try #require(VoyageLogUnits.barometer("1012 hPa")).isClose(to: 101_200))
        #expect(try #require(VoyageLogUnits.barometer("1012 millibars")).isClose(to: 101_200))
        #expect(try #require(VoyageLogUnits.barometer("1012mb")).isClose(to: 101_200))
        #expect(try #require(VoyageLogUnits.barometer("barometer 1,012.5")).isClose(to: 101_250))
        #expect(try #require(VoyageLogUnits.barometer("barometer 1012")).isClose(to: 101_200))
        #expect(try #require(VoyageLogUnits.barometer("one thousand twelve")).isClose(to: 101_200))
        #expect(try #require(VoyageLogUnits.barometer("101.2 kPa")).isClose(to: 101_200))
        #expect(try #require(VoyageLogUnits.barometer("29.92 inches")).isClose(to: 101_321, within: 1))
    }

    @Test(arguments: ["29.92", "ten twelve", "1012 psi", "1012 to 1010", "500 hPa", "barometer falling", "12"])
    func leavesAmbiguousPressureEmpty(words: String) {
        #expect(VoyageLogUnits.barometer(words) == nil)
    }

    /// A sign, a leading decimal point, a fraction, a gust or a bound changes what the number
    /// means. Each must leave the field empty, never become a different plausible value.
    @Test(arguments: [
        "-5 knots", "\u{2212}5 knots", "minus five knots", "negative 5 knots", "+5 knots", ".5 knots",
        "point five knots", "half a knot", "five and a half knots", "ten to fifteen knots", "10-15 knots",
        "15 knots gusting 20", "gusting 20 knots", "gusts of 20 knots", "over 20 knots", "up to 20 knots",
        "less than 5 knots", "max 20 knots", "wind -5 kn",
    ])
    func leavesSignedFractionalAndQualifiedSpeedsEmpty(words: String) {
        #expect(VoyageLogUnits.windSpeed(words) == nil)
        #expect(VoyageLogUnits.speed(words) == nil)
    }

    @Test(arguments: [
        "-1012 hPa", "minus 1012 hPa", "negative 1012", ".1012 hPa", "1012 and a half", "point 9 kPa",
    ])
    func leavesSignedOrFractionalPressureEmpty(words: String) {
        #expect(VoyageLogUnits.barometer(words) == nil)
    }

    @Test(arguments: ["-220 true", "minus 220 true", ".5 true", "-2 reefs", "minus two reefs", "half a reef"])
    func leavesSignedOrFractionalDirectionsAndReefsEmpty(words: String) {
        #expect(VoyageLogUnits.direction(words) == nil)
        #expect(VoyageLogUnits.reefs(words) == nil)
    }

    @Test func stillReadsGroupedAndDecimalNumbers() throws {
        let knot = 1852.0 / 3600
        #expect(try #require(VoyageLogUnits.barometer("1,013")).isClose(to: 101_300))
        #expect(try #require(VoyageLogUnits.barometer("1,013 hPa")).isClose(to: 101_300))
        #expect(try #require(VoyageLogUnits.barometer("29.92 inches")).isClose(to: 101_321, within: 1))
        #expect(try #require(VoyageLogUnits.windSpeed("twenty-five knots")).speed.isClose(to: 25 * knot))
        #expect(VoyageLogUnits.windSpeed("F-5")?.beaufort == 5)
        #expect(try #require(VoyageLogUnits.speed("0.5 knots")).isClose(to: 0.5 * knot))
        #expect(VoyageLogUnits.direction("north-northeast") == 22.5)
    }

    @Test func readsReefsEngineAndSeaState() {
        #expect(VoyageLogUnits.reefs("two reefs in the main") == 2)
        #expect(VoyageLogUnits.reefs("put in the second reef") == 2)
        #expect(VoyageLogUnits.reefs("2nd reef") == 2)
        #expect(VoyageLogUnits.reefs("double reefed main") == 2)
        #expect(VoyageLogUnits.reefs("full main") == 0)
        #expect(VoyageLogUnits.reefs("reefed the main") == nil)
        #expect(VoyageLogUnits.reefs("shook out the second reef") == nil)
        #expect(VoyageLogUnits.reefs("first reef then second reef") == nil)

        #expect(VoyageLogUnits.engine("engine on") == true)
        #expect(VoyageLogUnits.engine("motoring") == true)
        #expect(VoyageLogUnits.engine("engine off") == false)
        #expect(VoyageLogUnits.engine("stopped the engine") == false)
        #expect(VoyageLogUnits.engine("engine") == nil)
        #expect(VoyageLogUnits.engine("started then stopped") == nil)

        #expect(VoyageLogUnits.seaState("moderate sea") == .moderate)
        #expect(VoyageLogUnits.seaState("very rough") == .veryRough)
        #expect(VoyageLogUnits.seaState("flat calm") == .calm)
        #expect(VoyageLogUnits.seaState("slight to moderate") == nil)
        #expect(VoyageLogUnits.seaState("2 meter swell") == nil)
    }

    // MARK: Transcript to fields

    @Test func fillsFieldsFromTheWordsAndMarksThemUnconfirmed() throws {
        let transcript = "Reefed the main, wind 15 knots southwest, barometer 1012."
        let entry = VoyageLogExtraction.draft(
            transcript: transcript,
            spans: VoyageLogSpans(
                windSpeed: "15 knots", windDirection: "southwest", barometer: "barometer 1012",
                sails: "reefed the main"),
            time: 1_000)
        #expect(entry.transcript == transcript)
        #expect(try #require(entry.fields.windSpeed).isClose(to: 15 * 1852 / 3600))
        #expect(entry.fields.windBeaufort == nil)
        #expect(entry.fields.windDirection == 225)
        #expect(entry.fields.barometer == 101_200)
        #expect(entry.fields.sails == "reefed the main")
        #expect(entry.fields.reefs == nil)
        #expect(entry.text == "Reefed the main, wind 15 knots southwest, barometer 1012.")
        #expect(entry.unconfirmed == [.windSpeed, .windDirection, .barometer, .sails])
    }

    @Test func leavesAmbiguousFieldsEmptyWithTheTranscriptAsTheNote() {
        let entry = VoyageLogExtraction.draft(
            transcript: "wind 15 from 220, course 270 magnetic, engine on",
            spans: VoyageLogSpans(
                windSpeed: "wind 15", windDirection: "220", engine: "engine on", course: "course 270 magnetic"),
            time: 1_000)
        #expect(entry.fields.windSpeed == nil)
        #expect(entry.fields.windDirection == nil)
        #expect(entry.fields.course == nil)
        #expect(entry.fields.engineOn == true)
        #expect(entry.text == "wind 15 from 220, course 270 magnetic, engine on")
        #expect(entry.unconfirmed == [.engine])
    }

    @Test func dropsWordsThatAreNotInTheTranscript() {
        let entry = VoyageLogExtraction.draft(
            transcript: "wind fifteen knots",
            spans: VoyageLogSpans(windSpeed: "15 knots", barometer: "1012 hPa"),
            time: 1_000)
        #expect(entry.fields == VoyageLogFields())
        #expect(entry.text == "wind fifteen knots")
        #expect(entry.unconfirmed.isEmpty)
        #expect(entry.transcript == "wind fifteen knots")
        // A span must match whole words: "5 knots" is not in "15 knots".
        let partial = VoyageLogExtraction.draft(
            transcript: "wind 15 knots", spans: VoyageLogSpans(windSpeed: "5 knots"), time: 1_000)
        #expect(partial.fields.windSpeed == nil)
    }

    /// The model could copy a span that leaves out the word changing its number. The field
    /// stays empty; the note is the transcript.
    @Test func ignoresSpansThatLeaveOutASignGustOrRange() throws {
        let cases: [(transcript: String, span: String, note: String)] = [
            ("wind -5 knots", "5 knots", "wind -5 knots"),
            ("wind minus 5 knots", "5 knots", "wind minus 5 knots"),
            ("boat speed .5 knots", "5 knots", "boat speed .5 knots"),
            ("15 knots gusting 25 knots", "25 knots", "15 knots gusting 25 knots"),
            ("ten to fifteen knots", "fifteen knots", "ten to fifteen knots"),
        ]
        for (transcript, span, note) in cases {
            let entry = VoyageLogExtraction.draft(
                transcript: transcript, spans: VoyageLogSpans(windSpeed: span, speed: span), time: 1_000)
            #expect(entry.fields.windSpeed == nil, "\(transcript)")
            #expect(entry.fields.speed == nil, "\(transcript)")
            #expect(entry.text == note, "\(transcript)")
            #expect(entry.unconfirmed.isEmpty, "\(transcript)")
        }
        // A gust reaches the whole sentence, the mean wind too; said in its own sentence, the
        // mean wind is read.
        let gusting = VoyageLogExtraction.draft(
            transcript: "15 knots gusting 25", spans: VoyageLogSpans(windSpeed: "15 knots"), time: 1_000)
        #expect(gusting.fields.windSpeed == nil)
        let mean = VoyageLogExtraction.draft(
            transcript: "15 knots. Gusting 25", spans: VoyageLogSpans(windSpeed: "15 knots"), time: 1_000)
        #expect(try #require(mean.fields.windSpeed).isClose(to: 15 * 1852 / 3600))
        #expect(mean.text == "15 knots. Gusting 25")
    }

    /// A span clipped out of a range, a fraction or a bound must not become an exact
    /// reading: the words on both sides count, punctuation included. The field stays empty
    /// and the clause, as said, goes to the note.
    @Test(arguments: [
        ("wind 5-10 knots", "10 knots"),
        ("wind 5\u{2013}10 knots", "10 knots"),
        ("wind 5 - 10 knots", "10 knots"),
        ("1/2 knots", "2 knots"),
        ("10/15 knots", "15 knots"),
        ("20 knots maximum", "20 knots"),
        ("wind 15 knots max", "15 knots"),
        ("15 knots or more", "15 knots"),
        ("20 knots at least", "20 knots"),
        ("between 10 and 15 knots", "15 knots"),
        ("at least 20 knots", "20 knots"),
        ("about 15 knots", "15 knots"),
        ("around 15 knots", "15 knots"),
        ("up to 20 knots", "20 knots"),
        ("~15 knots", "15 knots"),
    ])
    func ignoresSpansClippedFromRangesFractionsAndBounds(transcript: String, span: String) {
        let entry = VoyageLogExtraction.draft(
            transcript: transcript, spans: VoyageLogSpans(windSpeed: span, speed: span), time: 1_000)
        #expect(entry.fields.windSpeed == nil)
        #expect(entry.fields.speed == nil)
        #expect(entry.text == transcript)
        #expect(entry.unconfirmed.isEmpty)
    }

    @Test(arguments: [
        ("barometer about 1012", "1012"), ("barometer 1010-1012 hPa", "1012 hPa"),
        ("course about 220 true", "220 true"),
        ("two or three reefs", "three reefs"),
    ])
    func ignoresClippedSpansForOtherNumbers(transcript: String, span: String) {
        let entry = VoyageLogExtraction.draft(
            transcript: transcript, spans: VoyageLogSpans(barometer: span, reefs: span, course: span), time: 1_000)
        #expect(entry.fields.barometer == nil)
        #expect(entry.fields.course == nil)
        #expect(entry.fields.reefs == nil)
        #expect(entry.text == transcript)
    }

    /// Ordinary neighbors still read: a trend, a direction after the speed, "of".
    @Test func readsSpansWithOrdinaryNeighbors() throws {
        let entry = VoyageLogExtraction.draft(
            transcript: "Barometer 1012 and falling, wind 15 knots at 220 true, boat speed of 6 knots",
            spans: VoyageLogSpans(
                windSpeed: "15 knots", windDirection: "220 true", barometer: "Barometer 1012", speed: "6 knots"),
            time: 1_000)
        #expect(entry.fields.barometer == 101_200)
        #expect(try #require(entry.fields.windSpeed).isClose(to: 15 * 1852 / 3600))
        #expect(entry.fields.windDirection == 220)
        #expect(try #require(entry.fields.speed).isClose(to: 6 * 1852 / 3600))
        #expect(entry.text == "Barometer 1012 and falling, wind 15 knots at 220 true, boat speed of 6 knots")
    }

    @Test(arguments: ["about 15 knots", "around 15 knots", "roughly 15 knots", "15 knots or so", "15ish knots"])
    func leavesApproximateSpeedsEmpty(words: String) {
        #expect(VoyageLogUnits.windSpeed(words) == nil)
        #expect(VoyageLogUnits.speed(words) == nil)
    }

    /// A whole span that is itself an estimate or a bound is not an exact reading either:
    /// the words and marks inside it count too (#310 re-check).
    @Test(arguments: [
        "~15 knots", "\u{2248}15 knots", "about 15 knots", "around 15 knots", "approx 15 knots", "roughly 15 knots",
        "15ish knots", "15-ish knots", "20+ knots", "20 knots plus", "15 knots or more", "20 knots or higher",
        "10 knots or less", "at least 20 knots", "at most 20 knots", "up to 20 knots", "over 20 knots",
        "under 10 knots", "above 20 knots", "below 10 knots", "<20 knots", ">20 knots",
    ])
    func ignoresWholeSpansThatAreApproximateOrBounded(words: String) {
        let transcript = "wind \(words)"
        let entry = VoyageLogExtraction.draft(
            transcript: transcript, spans: VoyageLogSpans(windSpeed: words, speed: words), time: 1_000)
        #expect(entry.fields.windSpeed == nil)
        #expect(entry.fields.speed == nil)
        #expect(entry.text == transcript)
        #expect(entry.unconfirmed.isEmpty)
    }

    /// A qualifier anywhere in the span counts, not only next to the number: a unit can
    /// stand between them (#310 re-check).
    @Test(arguments: [
        "wind 15 kts+", "wind 15+ kts", "wind 15 knots plus", "wind 15 kn or so", "barometer 1012 hPa or so",
        "barometer 1012 hPa+", "wind ~ 15 knots",
    ])
    func ignoresQualifiersAnywhereInTheSpan(transcript: String) {
        let words = transcript.split(separator: " ", maxSplits: 1).last.map(String.init) ?? transcript
        let entry = VoyageLogExtraction.draft(
            transcript: transcript, spans: VoyageLogSpans(windSpeed: words, barometer: words, speed: words),
            time: 1_000)
        #expect(entry.fields == VoyageLogFields())
        #expect(entry.text == transcript)
        #expect(entry.unconfirmed.isEmpty)
    }

    /// A reef count the words only imply ("full main" is 0, "no reefs" is 0) goes through
    /// the same guard as a said one (#310 re-check).
    @Test(
        arguments: [
            ("full main or first reef", "full main", nil),
            ("full main, maybe one reef", "full main", nil),
            ("one or no reefs", "no reefs", nil),
            ("one or no reefs", nil, "no reefs"),
            ("unreefed or one reef", "unreefed", nil),
            ("full main or first reef", nil, "full main"),
        ] as [(String, String?, String?)])
    func ignoresImpliedReefCountsFromAlternatives(transcript: String, sails: String?, reefs: String?) {
        let entry = VoyageLogExtraction.draft(
            transcript: transcript, spans: VoyageLogSpans(sails: sails, reefs: reefs), time: 1_000)
        #expect(entry.fields.reefs == nil)
        #expect(entry.fields.sails == nil)
        #expect(entry.text == transcript)
    }

    /// Every field that can produce a number, said or implied, including a sail plan's reef
    /// count, goes through the same guard, and still reads its plain number (#310 re-check).
    enum NumericField: CaseIterable, Sendable {
        case windSpeed, windDirection, barometer, course, speed, reefs, sails
        /// Reef counts the words only imply: "full main" (0) in a sail plan, "no reefs" (0).
        case fullMain, noReefs

        /// Two numbers to make a range of, and the words after them.
        var said: (low: String, high: String, unit: String) {
            switch self {
            case .windSpeed: ("10", "15", " knots")
            case .windDirection: ("220", "240", " degrees true")
            case .barometer: ("1010", "1012", " hPa")
            case .course: ("90", "100", " degrees true")
            case .speed: ("5", "6", " knots")
            case .reefs: ("two", "three", " reefs")
            case .sails: ("two", "three", " reefs in the main")
            case .fullMain: ("one reef", "full main", "")
            case .noReefs: ("one reef", "no reefs", "")
            }
        }

        func spans(_ span: String) -> VoyageLogSpans {
            switch self {
            case .windSpeed: VoyageLogSpans(windSpeed: span)
            case .windDirection: VoyageLogSpans(windDirection: span)
            case .barometer: VoyageLogSpans(barometer: span)
            case .course: VoyageLogSpans(course: span)
            case .speed: VoyageLogSpans(speed: span)
            case .reefs: VoyageLogSpans(reefs: span)
            case .sails, .fullMain: VoyageLogSpans(sails: span)
            case .noReefs: VoyageLogSpans(reefs: span)
            }
        }

        /// The number the field read, if any (for a sail plan, its reef count or its text).
        func read(_ fields: VoyageLogFields) -> Bool {
            switch self {
            case .windSpeed: fields.windSpeed != nil
            case .windDirection: fields.windDirection != nil
            case .barometer: fields.barometer != nil
            case .course: fields.course != nil
            case .speed: fields.speed != nil
            case .reefs, .noReefs: fields.reefs != nil
            case .sails, .fullMain: fields.sails != nil || fields.reefs != nil
            }
        }
    }

    enum Qualified: CaseIterable, Sendable {
        case range, dashed, slashed, approximate, tilde, orHigher, plus, alternative, maybe

        /// The transcript and the span the model gave.
        func said(_ field: NumericField) -> (transcript: String, span: String) {
            let (low, high, unit) = field.said
            return switch self {
            case .range: ("\(low) to \(high)\(unit)", "\(high)\(unit)")
            case .dashed: ("\(low)-\(high)\(unit)", "\(high)\(unit)")
            case .slashed: ("\(low)/\(high)\(unit)", "\(high)\(unit)")
            case .approximate: ("about \(high)\(unit)", "about \(high)\(unit)")
            case .tilde: ("~\(high)\(unit)", "~\(high)\(unit)")
            case .orHigher: ("\(high)\(unit) or higher", "\(high)\(unit) or higher")
            case .plus: ("\(high)+\(unit)", "\(high)+\(unit)")
            case .alternative: ("\(low)\(unit) or \(high)\(unit)", "\(high)\(unit)")
            case .maybe: ("\(high)\(unit), maybe \(low)\(unit)", "\(high)\(unit)")
            }
        }
    }

    @Test(arguments: NumericField.allCases, Qualified.allCases)
    func everyNumberGoesThroughTheSameGuard(field: NumericField, qualified: Qualified) {
        let (transcript, span) = qualified.said(field)
        let entry = VoyageLogExtraction.draft(transcript: transcript, spans: field.spans(span), time: 1_000)
        #expect(!field.read(entry.fields), "\(field) read \(span) from \(transcript)")
        #expect(entry.fields == VoyageLogFields())
        #expect(entry.text == transcript)

        let (_, high, unit) = field.said
        let plain = "\(high)\(unit)"
        let read = VoyageLogExtraction.draft(transcript: plain, spans: field.spans(plain), time: 1_000)
        #expect(field.read(read.fields), "\(field) did not read \(plain)")
    }

    /// The exact case from the re-check: the sail plan's words must not give a reef count
    /// that the reef words themselves don't.
    @Test func ignoresAReefCountClippedFromASailPlan() {
        let entry = VoyageLogExtraction.draft(
            transcript: "two to three reefs in the main",
            spans: VoyageLogSpans(sails: "three reefs in the main", reefs: "two to three reefs"), time: 1_000)
        #expect(entry.fields.reefs == nil)
        #expect(entry.fields.sails == nil)
        #expect(entry.text == "two to three reefs in the main")
    }

    /// A dash or a point that isn't part of a range still reads: "F-5", "a 15-knot
    /// breeze", "seven point five knots".
    @Test func readsDashesAndPointsThatAreNotRanges() throws {
        let entry = VoyageLogExtraction.draft(
            transcript: "wind F-5, a 15-knot breeze, speed seven point five knots",
            spans: VoyageLogSpans(windSpeed: "F-5", speed: "seven point five knots"), time: 1_000)
        #expect(entry.fields.windBeaufort == 5)
        #expect(try #require(entry.fields.speed).isClose(to: 7.5 * 1852 / 3600))
        #expect(entry.text == "wind F-5, a 15-knot breeze, speed seven point five knots")
    }

    @Test func takesTheReefCountFromTheSailPlan() {
        let entry = VoyageLogExtraction.draft(
            transcript: "Two reefs in the main and the staysail, force 6",
            spans: VoyageLogSpans(windSpeed: "force 6", sails: "Two reefs in the main and the staysail"),
            time: 1_000)
        #expect(entry.fields.reefs == 2)
        #expect(entry.fields.windBeaufort == 6)
        #expect(entry.unconfirmed == [.windSpeed, .sails, .reefs])
    }

    @Test func savesTheTranscriptOnlyWithoutAModel() {
        let entry = VoyageLogExtraction.transcriptOnly("wind 15 knots", time: 1_000)
        #expect(entry.transcript == "wind 15 knots")
        #expect(entry.fields == VoyageLogFields())
        #expect(entry.text == "wind 15 knots")
        #expect(entry.unconfirmed.isEmpty)
        #expect(!entry.isEmpty)
    }

    // MARK: Sentences (#310 re-check, round 5)

    /// A hedge in an earlier comma clause of the same sentence reaches the reading.
    @Test func aHedgeEarlierInTheSentenceLeavesTheReadingEmpty() {
        let entry = VoyageLogExtraction.draft(
            transcript: "Maybe a bit more, 15 knots", spans: VoyageLogSpans(windSpeed: "15 knots"), time: 1_000)
        #expect(entry.fields.windSpeed == nil)
        #expect(entry.text == "Maybe a bit more, 15 knots")
    }

    /// A hedge in another sentence doesn't: ";" ends a sentence.
    @Test func aHedgeInAnotherSentenceLeavesTheReadingAlone() throws {
        let entry = VoyageLogExtraction.draft(
            transcript: "Wind 15 knots; maybe we'll tack later", spans: VoyageLogSpans(windSpeed: "15 knots"),
            time: 1_000)
        #expect(try #require(entry.fields.windSpeed).isClose(to: 15 * 1852 / 3600))
        #expect(entry.text == "Wind 15 knots; maybe we'll tack later")
    }

    /// An implied count goes through the same guard, and the note keeps every word.
    @Test func anImpliedReefCountWithAHedgeIsNotRead() {
        let entry = VoyageLogExtraction.draft(
            transcript: "A reef, possibly two", spans: VoyageLogSpans(sails: "a reef"), time: 1_000)
        #expect(entry.fields.sails == nil)
        #expect(entry.fields.reefs == nil)
        #expect(entry.text == "A reef, possibly two")
    }

    /// A span said twice can't be placed, so its field stays empty, and the note keeps
    /// every word, including the hedge after the second one.
    @Test func aSpanSaidTwiceIsNotReadAndNothingIsDropped() {
        let transcript = "Wind 15 knots. Now wind 15 knots, maybe more"
        let entry = VoyageLogExtraction.draft(
            transcript: transcript, spans: VoyageLogSpans(windSpeed: "15 knots"), time: 1_000)
        #expect(entry.fields.windSpeed == nil)
        #expect(entry.text == transcript)
        #expect(entry.transcript == transcript)
    }

    /// A span cut from a hyphenated or slashed word is not read: "southwest" from
    /// "south-southwest". The whole word still reads.
    @Test func ignoresASpanCutFromAJoinedWord() {
        let cut = VoyageLogExtraction.draft(
            transcript: "wind south-southwest", spans: VoyageLogSpans(windDirection: "southwest"), time: 1_000)
        #expect(cut.fields.windDirection == nil)
        let whole = VoyageLogExtraction.draft(
            transcript: "wind north-northeast", spans: VoyageLogSpans(windDirection: "north-northeast"), time: 1_000)
        #expect(whole.fields.windDirection == 22.5)
    }

    /// Implied counts: "a reef" and "one reef" are 1, "full main" and "no reef" are 0,
    /// "second reef" is 2. Each reads on its own and goes through the guard.
    @Test(arguments: [
        ("a reef", 1), ("one reef", 1), ("full main", 0), ("no reef", 0), ("second reef", 2), ("unreefed", 0),
    ])
    func readsImpliedReefCountsThroughTheGuard(words: String, reefs: Int) {
        let plain = VoyageLogExtraction.draft(transcript: words, spans: VoyageLogSpans(sails: words), time: 1_000)
        #expect(plain.fields.reefs == reefs)
        #expect(plain.fields.sails == words)
        let hedged = "\(words), maybe more"
        let guarded = VoyageLogExtraction.draft(transcript: hedged, spans: VoyageLogSpans(sails: words), time: 1_000)
        #expect(guarded.fields.reefs == nil)
        #expect(guarded.fields.sails == nil)
        #expect(guarded.text == hedged)
    }

    /// Exact readings with hedge, range and bound markers placed at random: in the same
    /// sentence (next to the reading or in another comma clause) the field always stays
    /// empty; in an adjacent sentence it is read. Either way the entry keeps every word.
    @Test func markersInTheSameSentenceAlwaysLeaveTheFieldEmpty() {
        struct Generator {
            var state: UInt64
            mutating func next(_ count: Int) -> Int {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Int((state >> 33) % UInt64(count))
            }
        }
        /// A reading as said, the span the model gives, and whether the field was read.
        let readings: [(Int) -> (said: String, span: String, spans: VoyageLogSpans, read: (VoyageLogFields) -> Bool)] =
            [
                { n in
                    (
                        "wind \(n % 40 + 1) knots", "\(n % 40 + 1) knots", .init(windSpeed: "\(n % 40 + 1) knots"),
                        { $0.windSpeed != nil }
                    )
                },
                { n in
                    (
                        "barometer \(990 + n % 40) hPa", "\(990 + n % 40) hPa", .init(barometer: "\(990 + n % 40) hPa"),
                        { $0.barometer != nil }
                    )
                },
                { n in
                    (
                        "course \(n % 359) degrees true", "\(n % 359) degrees true",
                        .init(course: "\(n % 359) degrees true"), { $0.course != nil }
                    )
                },
                { n in
                    (
                        "boat speed \(n % 9 + 1) knots", "\(n % 9 + 1) knots", .init(speed: "\(n % 9 + 1) knots"),
                        { $0.speed != nil }
                    )
                },
                { n in
                    (
                        "wind from the southwest", "southwest", .init(windDirection: "southwest"),
                        { $0.windDirection != nil }
                    )
                },
                { n in
                    (
                        "\(["two", "three", "one"][n % 3]) reefs in the main",
                        "\(["two", "three", "one"][n % 3]) reefs in the main",
                        .init(sails: "\(["two", "three", "one"][n % 3]) reefs in the main"), { $0.reefs != nil }
                    )
                },
                { _ in ("full main", "full main", .init(sails: "full main"), { $0.reefs != nil }) },
                { _ in ("a reef", "a reef", .init(sails: "a reef"), { $0.reefs != nil }) },
            ]
        let markers = [
            "maybe", "perhaps", "possibly", "probably", "about", "around", "roughly", "approximately", "nearly",
            "almost", "up to", "at least", "at most", "over", "under", "above", "below", "max", "maximum", "minimum",
            "or so", "or more", "or less", "or higher", "or lower", "gusting", "between", "~", "+", "\u{2248}", "<",
            ">",
        ]
        let fillers = ["a bit", "later", "now", "this time", "we think"]
        let sentenceEnds = [". ", "; ", "! ", "? ", "\n"]
        var random = Generator(state: 310)
        for _ in 0..<600 {
            let make = readings[random.next(readings.count)]
            let (reading, _, spans, wasRead) = make(random.next(1_000))
            let marker = markers[random.next(markers.count)]
            let clause = "\(marker) \(fillers[random.next(fillers.count)])"
            let placement = random.next(5)
            let transcript: String
            switch placement {
            case 0: transcript = "\(clause), \(reading)"
            case 1: transcript = "\(reading), \(clause)"
            case 2: transcript = "\(marker) \(reading)"
            case 3: transcript = "\(reading) \(marker)"
            default:
                let end = sentenceEnds[random.next(sentenceEnds.count)]
                transcript = random.next(2) == 0 ? "\(reading)\(end)\(clause)" : "\(clause)\(end)\(reading)"
            }
            let entry = VoyageLogExtraction.draft(transcript: transcript, spans: spans, time: 1_000)
            if placement < 4 {
                #expect(!wasRead(entry.fields), "read from \(transcript)")
            } else {
                #expect(wasRead(entry.fields), "not read from \(transcript)")
            }
            // Nothing spoken is lost.
            #expect(entry.transcript == transcript)
            #expect(entry.text == transcript.trimmingCharacters(in: .whitespacesAndNewlines))
            let kept = Set(VoyageLogExtraction.words(entry.text))
            #expect(VoyageLogExtraction.words(transcript).allSatisfy(kept.contains), "\(transcript)")
        }
    }

    private func indexVersion(in folder: TempFolder) throws -> Int? {
        let data = try Data(contentsOf: folder.url.appendingPathComponent("index.json"))
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["version"] as? Int
    }
}

extension Double {
    fileprivate func isClose(to other: Double, within tolerance: Double = 1e-6) -> Bool {
        abs(self - other) <= tolerance
    }
}
