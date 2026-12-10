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

    // MARK: Spoken entries: the grammar

    private static let knot = 1852.0 / 3600

    /// The readings a spoken entry fills, as fields.
    private static func fill(_ transcript: String) -> VoyageLogEntry {
        VoyageLogExtraction.draft(transcript: transcript, time: 1_000)
    }

    /// Every exact phrasing of the closed grammar fills its fields, and only those.
    @Test(arguments: [
        ("Wind 15 knots", VoyageLogFields(windSpeed: 15 * knot)),
        ("Wind 15 knots from southwest", VoyageLogFields(windSpeed: 15 * knot, windDirection: 225)),
        ("Wind fifteen knots from the south west.", VoyageLogFields(windSpeed: 15 * knot, windDirection: 225)),
        // Review round 6: a spelled number is read to its last word, never "five knots".
        ("wind twenty five knots", VoyageLogFields(windSpeed: 25 * knot)),
        ("Wind speed 12 kn from SW", VoyageLogFields(windSpeed: 12 * knot, windDirection: 225)),
        ("Wind 15kts from N.E.", VoyageLogFields(windSpeed: 15 * knot, windDirection: 45)),
        ("Wind 15 knots from south southwest", VoyageLogFields(windSpeed: 15 * knot, windDirection: 202.5)),
        ("Wind 15 knots from 220 degrees true", VoyageLogFields(windSpeed: 15 * knot, windDirection: 220)),
        ("Wind force 5", VoyageLogFields(windSpeed: VoyageLogUnits.beaufortMidpoint(5), windBeaufort: 5)),
        (
            "Wind force five from west",
            VoyageLogFields(windSpeed: VoyageLogUnits.beaufortMidpoint(5), windBeaufort: 5, windDirection: 270)
        ),
        ("Wind from north northeast", VoyageLogFields(windDirection: 22.5)),
        ("Wind from N.E.", VoyageLogFields(windDirection: 45)),
        // Review round 5: a hedge in another sentence leaves the reading alone.
        ("Wind 15 knots; maybe we'll tack later", VoyageLogFields(windSpeed: 15 * knot)),
        ("Barometer 1012", VoyageLogFields(barometer: 101_200)),
        ("Barometer 1,013 hPa", VoyageLogFields(barometer: 101_300)),
        ("Pressure 1009 millibars", VoyageLogFields(barometer: 100_900)),
        ("Barometer 29.92 inches of mercury", VoyageLogFields(barometer: 29.92 * 3386.389)),
        ("Barometer one zero one two", VoyageLogFields(barometer: 101_200)),
        // Review round 9: "and" right after "hundred" or "thousand" is part of the number.
        ("Barometer one thousand and twelve", VoyageLogFields(barometer: 101_200)),
        ("Course one hundred and twelve true", VoyageLogFields(course: 112)),
        // Review round 10: a spoken number in one of its value's own forms.
        ("Course zero four five true", VoyageLogFields(course: 45)),
        ("Course one hundred twenty true", VoyageLogFields(course: 120)),
        ("Barometer one oh one two", VoyageLogFields(barometer: 101_200)),
        ("Wind one five knots", VoyageLogFields(windSpeed: 15 * knot)),
        ("Course 270 true", VoyageLogFields(course: 270)),
        ("Heading two seven zero degrees true", VoyageLogFields(course: 270)),
        ("Course 360 true", VoyageLogFields(course: 0)),
        ("Speed 6 knots", VoyageLogFields(speed: 6 * knot)),
        ("Boat speed 6.5 knots", VoyageLogFields(speed: 6.5 * knot)),
        ("Speed seven point five knots", VoyageLogFields(speed: 7.5 * knot)),
        ("Two reefs", VoyageLogFields(reefs: 2)),
        ("0 reefs", VoyageLogFields(reefs: 0)),
        ("Reef 1", VoyageLogFields(reefs: 1)),
        ("Engine on", VoyageLogFields(engineOn: true)),
        ("Motor stopped", VoyageLogFields(engineOn: false)),
        ("Sea moderate", VoyageLogFields(seaState: .moderate)),
        ("Sea state slight", VoyageLogFields(seaState: .slight)),
        ("Calm sea", VoyageLogFields(seaState: .calm)),
        ("Very rough seas", VoyageLogFields(seaState: .veryRough)),
        ("Wind 15 kn. Barometer 1012 hPa.", VoyageLogFields(windSpeed: 15 * knot, barometer: 101_200)),
        ("Wind 15 knots!", VoyageLogFields(windSpeed: 15 * knot)),
        // Review round 8: a sentence that is the phrase alone fills; other sentences can say
        // anything that isn't the field's.
        ("Wind 15 knots from southwest.", VoyageLogFields(windSpeed: 15 * knot, windDirection: 225)),
        ("Barometer 1012.", VoyageLogFields(barometer: 101_200)),
        ("Crew fine, all well. Engine off.", VoyageLogFields(engineOn: false)),
        // An ellipsis blocks only the sentences beside it.
        (
            "Wind 15 knots. Barometer 1012\u{2026} Engine off. Two reefs.",
            VoyageLogFields(windSpeed: 15 * knot, reefs: 2)
        ),
        // Review round 11: any case of A to Z is the same phrase.
        ("WIND 15 KNOTS FROM SOUTHWEST", VoyageLogFields(windSpeed: 15 * knot, windDirection: 225)),
        (
            "Wind 15 knots from southwest. Barometer 1012. Course 180 true. Speed 6 knots. Two reefs. Engine off. Moderate sea.",
            VoyageLogFields(
                windSpeed: 15 * knot, windDirection: 225, barometer: 101_200, reefs: 2, engineOn: false, course: 180,
                speed: 6 * knot, seaState: .moderate)
        ),
    ])
    func fillsTheExactPhrases(transcript: String, expected: VoyageLogFields) {
        let entry = Self.fill(transcript)
        #expect(entry.fields.isClose(to: expected), "\(entry.fields)")
        #expect(entry.unconfirmed == expected.filled)
        #expect(entry.text == transcript.trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(entry.transcript == transcript)
    }

    /// Every case the independent reviews found, in every round, plus the grammar's own
    /// rules: each leaves its field empty, and the note is the whole transcript.
    @Test(arguments: [
        // Round 1: signs, leading points, gusts
        ("Wind -5 knots", VoyageLogField.windSpeed), ("Wind \u{2212}5 knots", .windSpeed),
        ("Wind minus five knots", .windSpeed), ("Wind .5 knots", .windSpeed), ("Wind point five knots", .windSpeed),
        ("Wind gusting 20 knots", .windSpeed), ("Wind 15 knots gusting 20", .windSpeed),
        // Round 2: spans clipped from ranges, fractions and bounds
        ("Wind 5-10 knots", .windSpeed), ("Wind 5\u{2013}10 knots", .windSpeed), ("Speed 1/2 knots", .speed),
        ("Wind 20 knots maximum", .windSpeed), ("Wind 15 knots or more", .windSpeed),
        ("Wind 20 knots at least", .windSpeed), ("Wind between 10 and 15 knots", .windSpeed),
        ("Wind 10 to 15 knots", .windSpeed), ("Wind about 15 knots", .windSpeed), ("Wind around 15 knots", .windSpeed),
        ("Wind up to 20 knots", .windSpeed), ("Wind ~15 knots", .windSpeed), ("Wind 15 knots or so", .windSpeed),
        ("Wind 15ish knots", .windSpeed), ("Barometer 1012 to 1010", .barometer),
        ("Course 270 to 280 true", .course), ("Barometer -1012 hPa", .barometer), ("Course minus 220 true", .course),
        // Round 3: whole spans that are estimates or bounds, reef counts in sail plans
        ("Wind \u{2248}15 knots", .windSpeed), ("Wind 15-ish knots", .windSpeed), ("Wind 20+ knots", .windSpeed),
        ("Wind 20 knots or higher", .windSpeed), ("Wind 10 knots or less", .windSpeed),
        ("Wind at most 20 knots", .windSpeed), ("Wind <20 knots", .windSpeed), ("Wind >20 knots", .windSpeed),
        ("Wind \u{00B1}15 knots", .windSpeed), ("2-3 reefs", .reefs), ("Main with 2 or 3 reefs", .reefs),
        // Round 4: qualifiers anywhere, implied counts as alternatives
        ("Wind 15 kts+", .windSpeed), ("Wind 15+ kts", .windSpeed), ("Wind 15 knots plus", .windSpeed),
        ("Wind 15 kn or so", .windSpeed), ("Barometer 1012 hPa+", .barometer), ("Barometer 1012 hPa or so", .barometer),
        ("Full main or 1 reef", .reefs), ("One or no reefs", .reefs), ("Unreefed or one reef", .reefs),
        ("2 reefs, maybe 3", .reefs),
        // Round 5: a hedge earlier in the sentence, implied counts, a phrase said twice
        ("Maybe a bit more, wind 15 knots", .windSpeed), ("1 reef, possibly two", .reefs),
        ("Wind 15 knots. Now wind 15 knots, maybe more", .windSpeed),
        // Round 6: abbreviations, a reference in the next sentence, other spellings, changes
        ("Wind approx. 15 kn", .windSpeed), ("Maybe N.E. wind 15 knots", .windSpeed),
        ("Maybe N.E. wind 15 knots", .windDirection), ("Course 180. True wind was light.", .course),
        ("Wind 15 knots. Wind 15knots", .windSpeed), ("Barometer 1,013 hPa. \u{2026} Barometer 1013 hPa", .barometer),
        ("Wind up 15 knots", .windSpeed),
        // Round 7: a phrase must be its whole clause; every mention counts; compound ends
        ("Barometer 1012 pascals", .barometer), ("Engine off the boat for servicing", .engine),
        ("Moderate sea breeze", .seaState), ("One reef ahead", .reefs),
        ("Wind 15 knots. Wind-speed 15-knots.", .windSpeed), ("Course 180 true. Magnetic, correction.", .course),
        ("Wind 15 knots!?", .windSpeed), ("Wind 15 knots...?", .windSpeed), ("Wind from N.E. ahead", .windDirection),
        // Round 8: the sentence must be the phrase alone; ellipses and dashes or slashes
        // between words are marks
        ("Wind five/six knots", .windSpeed), ("Wind five\u{2014}six knots", .windSpeed),
        ("Wind from north/east", .windDirection), ("Wind 15 knots\u{2026} or so", .windSpeed),
        ("Wind 15 knots\u{2026} gusting", .windSpeed), ("One reef \u{2014} ahead", .reefs),
        ("Engine on / off", .engine), ("Barometer 29.92 inches (of water)", .barometer),
        ("Wind 15 knots... or so", .windSpeed), ("Wind 15 knots\u{2026}", .windSpeed),
        ("Engine off. \u{2026} Wind 15 knots", .engine), ("Engine off!... Crew fine", .engine),
        ("Wind 15 knots from south-southwest", .windDirection), ("Wind from north-northeast", .windDirection),
        ("Engine on, three boats in sight", .engine), ("Engine off, two reefs", .engine),
        ("Engine off, two reefs", .reefs), ("Crew fine, wind from N.E., all well", .windDirection),
        ("Wind 15 knots, nice day.", .windSpeed), ("\"Wind 15 knots\"", .windSpeed),
        // Round 9: two or more points, spaced or not, are an ellipsis, also after an
        // abbreviation, a number or an end, and at the very end
        ("Wind 15 knots from N.E.. or variable.", .windSpeed),
        ("Wind 15 knots from N.E.. or variable.", .windDirection),
        ("Wind 15 knots . . . or so.", .windSpeed), ("Wind 15 knots. . or so", .windSpeed),
        ("Wind from S.W.. Engine off.", .windDirection), ("Wind from S.W.. Engine off.", .engine),
        ("Barometer 1012. . . falling", .barometer), ("Barometer 1012 . . falling", .barometer),
        ("Two reefs . . or three", .reefs), ("Course 180 true. . maybe", .course), ("Wind 15 knots. .", .windSpeed),
        ("Wind from N.E. .", .windDirection), ("Speed 6 knots.\n.", .speed), ("Engine off. \u{2026}", .engine),
        // … a contraction or possessive names its field, in every field, with straight and
        // curly apostrophes; a contracted phrase never fills
        ("Wind 15 knots. Wind's now 20.", .windSpeed), ("Wind 15 knots. Wind\u{2019}s now 20.", .windSpeed),
        ("Wind from southwest. The northwest's dark.", .windDirection),
        ("Wind from southwest. Northwest\u{2019}s clearing.", .windDirection),
        ("Barometer 1012. Baro's falling.", .barometer), ("Barometer 1012. Pressure\u{2019}s dropping.", .barometer),
        ("Course 270 true. Heading's off.", .course), ("Course 270 true. Course\u{2019}ll change.", .course),
        ("Speed 6 knots. Speed's dropping.", .speed), ("Speed 6 knots. Speed\u{02BC}s up.", .speed),
        ("Two reefs. Reef's shaken out.", .reefs), ("Two reefs. Reef\u{2019}s in.", .reefs),
        ("Two reefs. Reef\u{2018}d again.", .reefs), ("Two reefs. The reefs' lines are tidy.", .reefs),
        ("Engine on. Motor\u{2019}s stopped.", .engine), ("Engine on. Motor's stopped.", .engine),
        ("Engine on. Engine'd overheat.", .engine), ("Sea moderate. Sea's building.", .seaState),
        ("Sea moderate. Swell\u{2019}s up.", .seaState), ("Engine's on", .engine), ("Wind's 15 knots", .windSpeed),
        ("Wind\u{2019}s from southwest", .windDirection),
        // … "and" inside a spoken number only right after "hundred" or "thousand"
        ("Wind twenty and five knots.", .windSpeed), ("Course two hundred twenty and five true", .course),
        ("Barometer nine hundred ninety and nine", .barometer), ("Speed twenty and two knots", .speed),
        ("Two and two reefs", .reefs),
        // Round 10: a spoken number only in one of its value's own forms, in every numeric
        // field
        ("Course one hundred and twenty zero true.", .course), ("Wind twenty zero knots", .windSpeed),
        ("Wind 15 knots from two hundred twenty zero true", .windDirection),
        ("Barometer one thousand twenty zero", .barometer), ("Speed zero five knots", .speed),
        ("Zero two reefs", .reefs), ("Reef zero zero", .reefs), ("Wind force zero five", .windSpeed),
        ("Wind ten five knots", .windSpeed), ("Course one hundred hundred true", .course),
        // … and only allowlisted characters: any other blocks its sentence and the one
        // beside it
        ("Wind 15 knots. \u{2025} or so.", .windSpeed), ("Wind 15 knots. \u{2024} or so.", .windSpeed),
        ("Wind 15 knots. \u{22EF} or so", .windSpeed), ("Wind 15 knots. \u{FE19} or so", .windSpeed),
        ("Wind 15 knots.\u{FF0E} or so", .windSpeed), ("Wind 15 knots. \u{3002}Gusting", .windSpeed),
        ("Wind 15 knots. \u{2022} two reefs", .windSpeed), ("Wind 15 knots. ~20 later", .windSpeed),
        ("Two reefs.\u{2014}Maybe three", .reefs), ("Wind 15 knots.\u{00A0}or so", .windSpeed),
        ("Wind 15 knots. \u{FF27}usting", .windSpeed), ("Engine on.\u{2025}", .engine),
        ("Engine on. Checked the motor\u{FF53}", .engine),
        ("Barometer 1012 \u{2025}", .barometer), ("Wind 15 knots\u{FF0E}", .windSpeed),
        // Round 11: the round trip. What was said must be a form of what was read: the
        // Kelvin sign in every keyword it could stand in, …
        ("Wind 15 \u{212A}nots.", .windSpeed), ("Wind 15 \u{212A}n", .windSpeed), ("Wind 15 \u{212A}t", .windSpeed),
        ("Wind 15 \u{212A}ts", .windSpeed), ("Wind 15\u{212A}ts", .windSpeed), ("Speed 6 \u{212A}ns", .speed),
        ("Speed 6 \u{212A}NOTS", .speed),
        // … other letters that fold to ASCII outside it (\u{017F}, ligatures, dotless and
        // dotted i) and a Cyrillic "\u{043E}", …
        ("Wind 15 knot\u{017F}", .windSpeed), ("\u{017F}ea moderate", .seaState), ("Engine o\u{FB00}", .engine),
        ("\u{FB01}ve reefs", .reefs), ("W\u{0131}nd 15 knots", .windSpeed), ("Eng\u{0130}ne on", .engine),
        ("W\u{0130}ND 15 KNOTS", .windSpeed), ("Mot\u{043E}r on", .engine), ("Engine \u{043E}n", .engine),
        // … numbers in no form of their value, …
        ("Wind force 0,010.", .windSpeed), ("Barometer 1,0,12", .barometer), ("Barometer 10,12 hPa", .barometer),
        ("01 reefs", .reefs), ("Wind force 007", .windSpeed), ("Wind 15.0 knots", .windSpeed),
        ("Speed 06 knots", .speed), ("Course 0180 true", .course),
        // … dotted words that are no compass abbreviation, …
        ("Wind 15 k.n.o.t.s.", .windSpeed), ("E.n.g.i.n.e. on", .engine), ("Engine o.n.", .engine),
        ("Course 180 t.r.u.e.", .course), ("Wind from s.o.u.t.h.w.e.s.t.", .windDirection),
        // … and more than one end mark.
        ("Wind 15 knots!!", .windSpeed), ("Wind 15 knots .", .windSpeed), ("Wind from N.E.!", .windDirection),
        ("Wind 15\tknots", .windSpeed),
        // Round 12: only U+0020 is a space. A tab, a line break or any other whitespace or
        // control character is a blocking mark, never an end, and is never trimmed.
        ("Engine off.\tSea calm.", .engine), ("Engine off.\tSea calm.", .seaState), ("Engine off\t", .engine),
        ("Engine off.\nSea calm.", .engine), ("Engine off.\nSea calm.", .seaState), ("Engine off\r\n", .engine),
        ("Wind 15 knots from southwest\nbarometer 1012", .windSpeed),
        ("Wind 15 knots from southwest\nbarometer 1012", .barometer), ("Engine off.\u{000C}", .engine),
        ("Engine off\u{2028}", .engine), ("Engine off.\u{000B}Sea calm.", .seaState),
        // … only the documented phrases: "wind force <N>", …
        ("Wind speed force 5.", .windSpeed), ("Wind speed force five from west", .windSpeed),
        // … and only the documented spellings
        ("Wind 15 kns.", .windSpeed), ("Speed 6 kns", .speed), ("Barometer 1012 hectopascal", .barometer),
        ("Barometer 1012 mbars", .barometer), ("Barometer 1012 millibar", .barometer),
        ("Barometer 29.92 inch", .barometer), ("Barometer 29.92 inHg", .barometer), ("Baro 1012", .barometer),
        ("Course 270 deg true", .course), ("Course 270 degree true", .course), ("Course 270\u{00B0} true", .course),
        ("1 reef", .reefs), ("Wind from southwesterly", .windDirection), ("Seas moderate", .seaState),
        ("Seas state moderate", .seaState), ("Wind from the 220 true", .windDirection),
        // The mention scan still counts the other spellings.
        ("Wind 15 knots. Gusts 20 kns", .windSpeed), ("Barometer 1012. Was 29.8 inHg", .barometer),
        ("Course 270 true. Or 268 deg", .course),
        // The grammar's own rules: something else said about the field anywhere
        ("Wind 15 knots. Now 20 knots", .windSpeed), ("Speed 6 knots. Later 7 knots", .speed),
        ("Barometer 1012. It read 1009 an hour ago", .barometer),
        ("Wind 15 knots from southwest. Later west", .windDirection), ("Engine on. Engine off", .engine),
        ("Sea moderate. The sea was rough", .seaState), ("Two reefs. Reefed again", .reefs),
        ("Course 270 true. Course 280 true", .course),
        // … another number, a marker, a question, a forecast or apparent wind in the sentence
        ("Wind 15 knots, 2 reefs", .windSpeed), ("Wind 15 knots, 2 reefs", .reefs),
        ("Three boats in sight, wind 15 knots", .windSpeed), ("Wind 15 knots?", .windSpeed),
        ("Apparent wind 15 knots", .windSpeed), ("Forecast wind 20 knots", .windSpeed),
        ("Wind 15 knots, not 20", .windSpeed), ("Sea moderate to rough", .seaState), ("Maybe engine on", .engine),
        ("Second reef, 2 reefs", .reefs), ("Wind 15 knots increasing", .windSpeed),
        // … or a phrase that isn't the grammar's
        ("Wind 15 knots from 220", .windSpeed), ("Course 270 magnetic", .course), ("Course 270", .course),
        ("Wind 15 knots from south west by south", .windDirection), ("Wind speed fifteen", .windSpeed),
        ("Speed 200 knots", .speed), ("Barometer 500", .barometer), ("Pressure 1012", .barometer),
        ("Wind force 13", .windSpeed), ("5 reefs", .reefs), ("Full main", .reefs), ("Second reef", .reefs),
        ("Wind 15 knots, 1012", .windSpeed),
    ])
    func leavesTheFieldEmpty(transcript: String, field: VoyageLogField) {
        let entry = Self.fill(transcript)
        #expect(!entry.fields.filled.contains(field), "\(entry.fields)")
        #expect(!entry.unconfirmed.contains(field))
        #expect(entry.text == transcript.trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(entry.transcript == transcript)
    }

    /// The closed word lists in docs/voyage-log.md are the contract: the code's unit tables
    /// equal them, and every word of every generated phrase is a documented word, a number
    /// word or a compass point.
    @Test func phraseWordsAreExactlyTheDocumentedLists() throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let docs = try String(contentsOf: repository.appendingPathComponent("docs/voyage-log.md"), encoding: .utf8)
        /// A bullet "- <name>: a, b, c" (it may wrap onto indented lines), lowercased.
        func list(_ name: String) throws -> Set<String> {
            let lines = docs.components(separatedBy: "\n")
            let start = try #require(lines.firstIndex { $0.hasPrefix("- \(name): ") })
            var text = String(lines[start].dropFirst("- \(name): ".count))
            for line in lines[(start + 1)...] {
                guard line.hasPrefix("  "), !line.hasPrefix("  -") else { break }
                text += " " + line.trimmingCharacters(in: .whitespaces)
            }
            return Set(text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        }
        let knots = try list("Knot spellings")
        let pressure = try list("Pressure units")
        let inches = try list("Inch units")
        let degrees = try list("Degree units")
        let magnetic = try list("Magnetic references")
        let douglas = try list("Douglas names")
        let keywords = try list("Keywords")
        #expect(VoyageLogUnits.knotWords == knots)
        #expect(VoyageLogUnits.hectopascalWords == pressure)
        #expect(VoyageLogUnits.inchWords == inches)
        #expect(VoyageLogUnits.degreeWords == degrees)
        #expect(VoyageLogUnits.magneticWords == magnetic)
        #expect(Set(VoyageLogExtraction.douglasNames.keys).union(["very rough", "very high"]) == douglas)

        // Every word the round trip can accept.
        typealias Said = VoyageLogExtraction.Said
        let directions: [Said.Direction?] = [
            nil, .compass(225), .compass(22.5), .degrees(220, magnetic: false), .degrees(220, magnetic: true),
        ]
        var said: [Said] = directions.flatMap { direction in
            [Said.wind(speed: .knots(15), from: direction), .wind(speed: .force(5), from: direction)]
        }
        said += directions.compactMap { $0.map { Said.wind(speed: nil, from: $0) } }
        said += [
            .barometer(1012, inches: false), .barometer(29.92, inches: true), .course(.degrees(270, magnetic: false)),
            .course(.degrees(45, magnetic: true)), .boatSpeed(6.5), .reefs(2), .engine(on: true), .engine(on: false),
        ]
        said += [VoyageSeaState.calm, .smooth, .slight, .moderate, .rough, .veryRough, .high, .veryHigh, .phenomenal]
            .map(Said.sea)
        var numberWords = Set((0..<2_000).flatMap(VoyageLogUnits.spokenForms(of:)).flatMap { $0.split(separator: " ") })
            .map(String.init)
        numberWords += (0...9).flatMap(VoyageLogUnits.digitNames) + ["point"]
        let compassWords =
            VoyageLogUnits.compassParts.union(VoyageLogUnits.compassPointNames)
            .union(VoyageLogUnits.compassAbbreviations)
        var words = Set<String>()
        for reading in said {
            let forms = VoyageLogExtraction.surfaceForms(reading)
            #expect(!forms.isEmpty, "\(reading)")
            for form in forms {
                for word in form.split(separator: " ") {
                    // "15kts": the unit after the digits.
                    let unit = String(word.drop { $0.isNumber || $0 == "." || $0 == "," })
                    let letters = unit.filter { $0 != "." }
                    if unit.isEmpty || numberWords.contains(unit) || compassWords.contains(letters) { continue }
                    words.insert(unit)
                }
            }
        }
        let documented = keywords.union(knots).union(pressure).union(inches).union(degrees).union(magnetic)
            .union(douglas.flatMap { $0.split(separator: " ").map(String.init) })
        #expect(
            words == documented,
            "undocumented: \(words.subtracting(documented)), unused: \(documented.subtracting(words))")
    }

    @Test func splitsSentencesAtEndsButNotAbbreviationsOrPoints() {
        let sentences = VoyageLogExtraction.sentences("Wind approx. 15 kn. Barometer 29.92 inches; Maybe N.E.; ok? .5")
        #expect(sentences.count == 5)
        #expect(sentences[0].tokens == [.word("wind"), .word("approx"), .abbreviationEnd, .number(15), .word("kn")])
        #expect(sentences[1].tokens == [.word("barometer"), .number(29.92), .word("inches")])
        #expect(sentences[2].tokens == [.word("maybe"), .word("ne"), .abbreviationEnd])
        #expect(sentences[3].tokens == [.word("ok")] && sentences[3].isQuestion)
        #expect(sentences[4].tokens == [.word("point"), .number(5)])
        // No punctuation: one sentence.
        #expect(VoyageLogExtraction.sentences("wind 15 knots barometer 1012").count == 1)
        // A run of ends is one end, a question if it has a "?".
        let runs = VoyageLogExtraction.sentences("Wind 15 knots!? Engine off?! Sea calm. Ok")
        #expect(runs.map(\.isQuestion) == [true, true, false, false])
        // A dash or slash is a mark between words, and between numbers said in words.
        #expect(
            VoyageLogExtraction.sentences("wind-speed 15-knots five/six")[0].tokens == [
                .word("wind"), .mark("-"), .word("speed"), .number(15), .mark("-"), .word("knots"), .number(5),
                .mark("/"), .number(6),
            ])
        // An ellipsis is a mark, never an end; after an end it marks the sentence before too.
        let ellipses = VoyageLogExtraction.sentences("Wind 15 knots\u{2026} or so. Engine off! ... Sea calm...? Ok")
        #expect(ellipses.count == 4)
        #expect(
            ellipses[0].tokens == [
                .word("wind"), .number(15), .word("knots"), .mark("\u{2026}"), .word("or"), .word("so"),
            ])
        #expect(ellipses[1].tokens == [.word("engine"), .word("off"), .mark("\u{2026}")])
        #expect(
            ellipses[2].tokens == [.mark("\u{2026}"), .word("sea"), .word("calm"), .mark("\u{2026}")]
                && ellipses[2].isQuestion)
        #expect(ellipses[3].tokens == [.mark("\u{2026}"), .word("ok")])
        #expect(VoyageLogExtraction.sentences("Engine off...?").count == 1)
        // Ellipses are found first: two or more points, spaced or not, take no abbreviation
        // or end's point ("N.E..", ". .", ". . .").
        let ellipsis = VoyageLogExtraction.Token.mark("\u{2026}")
        #expect(
            VoyageLogExtraction.sentences("Wind from N.E...").map(\.tokens)
                == [[.word("wind"), .word("from"), .word("ne"), ellipsis]])
        #expect(
            VoyageLogExtraction.sentences("Wind from N.E.. or variable.").map(\.tokens)
                == [
                    [.word("wind"), .word("from"), .word("ne"), ellipsis, .word("or"), .word("variable")]
                ])
        #expect(
            VoyageLogExtraction.sentences("Wind 15 knots . . . or so.").map(\.tokens)
                == [[.word("wind"), .number(15), .word("knots"), ellipsis, .word("or"), .word("so")]])
        #expect(
            VoyageLogExtraction.sentences("Barometer 1012. . falling").map(\.tokens)
                == [[.word("barometer"), .number(1012), ellipsis, .word("falling")]])
        #expect(
            VoyageLogExtraction.sentences("Wind 15 knots. .").map(\.tokens)
                == [[.word("wind"), .number(15), .word("knots"), ellipsis]])
        // One point is still an end, a decimal point or an abbreviation's.
        #expect(VoyageLogExtraction.sentences("Barometer 29.92 inches. Wind from N.E.").count == 2)
        // Every character outside the allowlist is a blocking mark, like an ellipsis.
        let leader = VoyageLogExtraction.Token.mark("\u{2025}")
        #expect(
            VoyageLogExtraction.sentences("Wind 15 knots. \u{2025} or so. Engine off").map(\.tokens)
                == [
                    [.word("wind"), .number(15), .word("knots"), leader],
                    [leader, .word("or"), .word("so")], [.word("engine"), .word("off")],
                ])
        #expect(
            VoyageLogExtraction.sentences("Wind 15 knots\u{FF0E} Engine off\u{3002}").map(\.tokens)
                == [
                    [
                        .word("wind"), .number(15), .word("knots"), .mark("\u{FF0E}"), .word("engine"), .word("off"),
                        .mark("\u{3002}"),
                    ]
                ])
        // Every apostrophe is read as "'".
        #expect(
            VoyageLogExtraction.sentences("Motor's motor\u{2019}s motor\u{2018}s motor\u{02BC}s")[0].tokens
                == Array(repeating: .word("motor's"), count: 4))
    }

    @Test func readsSpelledNumbersToTheirLastWord() {
        func numbers(_ text: String) -> [Double] {
            VoyageLogExtraction.sentences(text).flatMap(\.tokens).compactMap(\.number)
        }
        #expect(numbers("twenty five") == [25])
        #expect(numbers("one zero one two") == [1012])
        #expect(numbers("one hundred and twelve") == [112])
        #expect(numbers("seven point five") == [7.5])
        #expect(numbers("1,013 and 29.92") == [1013, 29.92])
        #expect(numbers("five twenty") == [5, 20])
    }

    @Test func savesTheTranscriptOnlyWhenListeningEndedEarly() {
        let entry = VoyageLogExtraction.transcriptOnly(" Wind 15 knots ", time: 1_000)
        #expect(entry.text == "Wind 15 knots")
        #expect(entry.transcript == " Wind 15 knots ")
        #expect(entry.fields == VoyageLogFields())
        #expect(entry.unconfirmed.isEmpty)
    }

    // MARK: Spoken entries: the property

    /// A reading said in the grammar's words, in one of its spellings.
    struct SaidReading {
        var phrase: String
        var field: VoyageLogField
        var fields: VoyageLogFields
        /// What the phrase says, for the round trip.
        var said: VoyageLogExtraction.Said
        /// The same reading with a unit the grammar doesn't know, for fields with units.
        var unknownUnit: String? = nil
        /// The phrase is no form of what it says: a number in no spoken form of its value
        /// ("twenty zero", "05", "15.0"), a lookalike letter ("\u{212A}nots"), a dotted word.
        var malformed = false
    }

    /// Words of each field: said in another sentence, they leave it empty.
    static let fieldMentions: [VoyageLogField: [String]] = [
        .windSpeed: ["wind", "knots", "breeze"], .windDirection: ["wind", "west", "true", "magnetic"],
        .barometer: ["barometer", "pressure", "hPa", "pascals", "millibars"],
        .course: ["course", "heading", "true", "magnetic", "degrees"], .speed: ["speed", "knots", "SOG"],
        .reefs: ["reef", "reefs", "reefed"], .engine: ["engine", "motor", "motoring"],
        .seaState: ["sea", "swell", "rough", "calm"],
    ]

    private static let ones = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
        "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen",
    ]
    private static let tens = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]

    /// 0 to 99 in words ("twenty five"); larger numbers digit by digit ("one zero one two").
    static func spelled(_ number: Int) -> String {
        if number < 20 { return ones[number] }
        if number < 100 { return number % 10 == 0 ? tens[number / 10] : "\(tens[number / 10]) \(ones[number % 10])" }
        return String(number).map { ones[Int(String($0))!] }.joined(separator: " ")
    }

    struct Generator {
        var state: UInt64
        mutating func next(_ count: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(count))
        }
        mutating func chance(_ percent: Int) -> Bool { next(100) < percent }
        mutating func pick<T>(_ items: [T]) -> T { items[next(items.count)] }
    }

    /// A random reading from the grammar, said with random spellings.
    static func randomReading(_ random: inout Generator) -> SaidReading {
        var malformed = false
        /// Digits, words, or now and then a spelling that is no form of the value ("twenty
        /// zero", "zero five", "05", "5.0"), which the parser could still read.
        func number(_ value: Int) -> String {
            if random.chance(12) {
                malformed = true
                return random.pick([malformedSpelling(value), "0\(value)", "\(value).0"].compactMap { $0 })
            }
            return random.chance(50) ? spelled(value) : String(value)
        }
        var reading: SaidReading
        switch random.next(8) {
        case 0:
            let knots = random.next(40) + 1
            let unit = random.pick(["knots", "kn", "kts"])
            let said = number(knots)
            reading = SaidReading(
                phrase: "wind \(said) \(unit)", field: .windSpeed,
                fields: VoyageLogFields(windSpeed: Double(knots) * knot),
                said: .wind(speed: .knots(Double(knots)), from: nil),
                unknownUnit: "wind \(knots) \(random.pick(["mph", "km/h", "metres per second"]))")
        case 1:
            let (name, bearing) = random.pick([
                ("southwest", 225.0), ("south west", 225), ("SW", 225), ("north-northeast", 22.5), ("west", 270),
                ("N.E.", 45),
            ])
            reading = SaidReading(
                phrase: "wind from \(name)", field: .windDirection, fields: VoyageLogFields(windDirection: bearing),
                said: .wind(speed: nil, from: .compass(bearing)))
        case 2:
            let hectopascals = 980 + random.next(60)
            let said = number(hectopascals)
            let phrase = random.pick([
                "barometer \(said)", "barometer \(said) hPa", "pressure \(said) millibars",
            ])
            reading = SaidReading(
                phrase: phrase, field: .barometer, fields: VoyageLogFields(barometer: Double(hectopascals) * 100),
                said: .barometer(Double(hectopascals), inches: false),
                unknownUnit: "barometer \(hectopascals) \(random.pick(["pascals", "psi", "torr", "bars"]))")
        case 3:
            let bearing = random.next(360)
            let digits = String(format: "%03d", bearing)
            let said = random.chance(50) ? digits.map { ones[Int(String($0))!] }.joined(separator: " ") : digits
            let phrase = random.pick(["course \(said) true", "heading \(said) degrees true"])
            reading = SaidReading(
                phrase: phrase, field: .course, fields: VoyageLogFields(course: Double(bearing)),
                said: .course(.degrees(Double(bearing), magnetic: false)),
                unknownUnit: "course \(bearing) \(random.pick(["grads", "relative", "grid"]))")
        case 4:
            let knots = random.next(12) + 1
            let said = number(knots)
            let phrase = random.pick(["speed \(said) knots", "boat speed \(said) kn"])
            reading = SaidReading(
                phrase: phrase, field: .speed, fields: VoyageLogFields(speed: Double(knots) * knot),
                said: .boatSpeed(Double(knots)),
                unknownUnit: "speed \(knots) \(random.pick(["mph", "km/h"]))")
        case 5:
            let reefs = random.next(4)
            let said = number(reefs)
            let phrase = random.pick(["\(said) reefs", "reef \(said)"])
            reading = SaidReading(
                phrase: phrase, field: .reefs, fields: VoyageLogFields(reefs: reefs),
                said: .reefs(Double(reefs)))
        case 6:
            let on = random.chance(50)
            reading = SaidReading(
                phrase: on ? "engine on" : "engine off", field: .engine, fields: VoyageLogFields(engineOn: on),
                said: .engine(on: on))
        default:
            let (phrase, state) = random.pick([
                ("sea moderate", VoyageSeaState.moderate), ("rough sea", .rough), ("sea state slight", .slight),
                ("very high seas", .veryHigh),
            ])
            reading = SaidReading(
                phrase: phrase, field: .seaState, fields: VoyageLogFields(seaState: state),
                said: .sea(state))
        }
        // Any case is the same phrase.
        if random.chance(10) { reading.phrase = reading.phrase.uppercased() }
        if random.chance(6), let k = reading.phrase.firstIndex(where: { $0 == "k" || $0 == "K" }) {
            // The Kelvin sign, which folds to "k" outside ASCII.
            reading.phrase.replaceSubrange(k...k, with: "\u{212A}")
            malformed = true
        }
        if random.chance(5), let first = reading.phrase.split(separator: " ").first, first.count > 1,
            first.allSatisfy(\.isLetter)
        {
            // A dotted word that is no compass abbreviation: "e.n.g.i.n.e. on".
            reading.phrase = first.map { "\($0)." }.joined() + reading.phrase.dropFirst(first.count)
            malformed = true
        }
        reading.malformed = malformed
        return reading
    }

    /// A spelling the old parser read as one number but that is none of the value's spoken
    /// forms: "zero five" for 5 (a leading zero short of three digits), "twenty zero" for
    /// 20 to 99, "nine hundred eighty zero" for 980, "one thousand twenty zero" for 1020.
    static func malformedSpelling(_ value: Int) -> String? {
        if value < 10 { return "zero \(ones[value])" }
        if (20..<100).contains(value) { return "\(tens[value / 10]) zero" }
        if (100..<1000).contains(value), value % 100 >= 20 {
            return "\(ones[value / 100]) hundred \(tens[value % 100 / 10]) zero"
        }
        if (1000..<1100).contains(value), value % 1000 >= 20 { return "one thousand \(tens[value % 1000 / 10]) zero" }
        return nil
    }

    /// Sentences made from the grammar, with markers, other numbers, trailing words, unknown
    /// units, dashes and slashes between words, ellipses, repeats (hyphenated too), the
    /// field's words in other sentences and compound ends placed at random. A field fills
    /// exactly when its sentence is the phrase alone and not a question, no ellipsis touches
    /// that sentence, the phrase is said once, and no other sentence names the field. Every
    /// word is kept.
    @Test func fillsOnlyASingleExactPhraseInAPlainSentence() {
        let markers = [
            "maybe", "perhaps", "possibly", "probably", "about", "around", "roughly", "approximately", "approx.",
            "nearly", "almost", "up to", "at least", "at most", "over", "under", "above", "below", "max", "maximum",
            "minimum", "or so", "or more", "or less", "or higher", "or lower", "gusting", "gusts", "between",
            "increasing", "dropping", "up", "down", "more", "less", "not", "~", "+", "\u{2248}", "<", ">",
        ]
        let fillers = ["all well", "crew fine", "lovely day", "tacked onto port"]
        let ends = [
            ". ", "; ", "! ", "\n", "? ", "!? ", "...? ", "?! ", "\u{2026} ", "?? ", ".. ", "!! ", ". \u{2026} ",
            "!... ", ". . ", " . . . ", ".\n. ",
        ]
        /// Two or more points, spaced or not, or a "…": an ellipsis.
        func hasEllipsis(_ text: String) -> Bool { text.filter { $0 == "." }.count >= 2 || text.contains("\u{2026}") }
        /// The points a text ends with ("N.E." ends with one), which join the end after it.
        func pointsAtEnd(_ text: String) -> String { String(text.reversed().prefix { $0 == "." }) }
        /// Characters outside the allowlist: each blocks its sentence, and the one beside it
        /// when only an end separates them.
        let outside = [
            "\u{2025}", "\u{2024}", "\u{22EF}", "\u{FE19}", "\u{FF0E}", "\u{3002}", "\u{2022}", "~", "\u{2014}", "*",
            "#",
            "(", "\"", "\u{201C}", "@", "&", "=", ":", "-", "/", "\u{00A0}", "\u{FF37}", "\u{00E9}", "\u{00BA}",
            "\t", "\n", "\u{2028}",
        ]
        func isAllowed(_ character: Character) -> Bool {
            (character.isASCII && (character.isLetter || character.isNumber || " .,?!;'".contains(character)))
                || "\u{00B0}\u{2019}\u{2018}\u{02BC}".contains(character)
        }
        /// Whether a sentence's text starts or ends with a character outside the allowlist,
        /// so it blocks the sentence after or before it too.
        func startsBlocked(_ text: String) -> Bool { text.first(where: { $0 != " " }).map { !isAllowed($0) } ?? false }
        func endsBlocked(_ text: String) -> Bool { text.last(where: { $0 != " " }).map { !isAllowed($0) } ?? false }
        let tensAndUnits =
            #"\b(twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety) (one|two|three|four|five|six|seven|eight|nine)\b"#
        let trailingWords = ["ahead", "for servicing", "today", "the boat", "now", "astern", "steady"]
        var random = Generator(state: 311)
        var filledCount = 0
        for _ in 0..<1_000 {
            let reading = Self.randomReading(&random)
            func otherNumber() -> String {
                let boats = random.next(8) + 2
                return "\(random.chance(50) ? Self.spelled(boats) : String(boats)) boats in sight"
            }
            func markerClause() -> String { "\(random.pick(markers)) \(random.pick(fillers))" }
            /// A plain end most of the time, otherwise a compound one, a question or an ellipsis.
            func end() -> String { random.chance(65) ? random.pick([". ", "; ", "! ", "\n"]) : random.pick(ends) }

            // The phrase's own sentence: the phrase alone, or with anything else in it.
            var extra = reading.phrase.contains("-") || reading.malformed  // "north-northeast", "twenty zero"
            let unknownUnit = reading.unknownUnit != nil && random.chance(10)
            var sentence = unknownUnit ? reading.unknownUnit! : reading.phrase
            extra = extra || unknownUnit
            if let range = sentence.range(of: tensAndUnits, options: .regularExpression), random.chance(40) {
                // "twenty and five": "and" ends the number, so this isn't the phrase.
                let words = sentence[range].split(separator: " ")
                sentence.replaceSubrange(range, with: "\(words[0]) and \(words[1])")
                extra = true
            }
            if random.chance(10), let space = sentence.firstIndex(of: " ") {
                // A dash or slash between words: "wind/15 knots", "engine\u{2014}off".
                sentence.replaceSubrange(space...space, with: random.pick(["-", "/", "\u{2014}", " / ", " - "]))
                extra = true
            }
            if random.chance(12) {
                sentence += " \(random.pick(trailingWords))"
                extra = true
            }
            if random.chance(8) {
                // A character outside the allowlist, anywhere in the phrase's sentence.
                let character = random.pick(outside)
                switch random.next(3) {
                case 0: sentence = character + sentence
                case 1: sentence += character
                default:
                    if let space = sentence.firstIndex(of: " ") {
                        sentence.replaceSubrange(space...space, with: " \(character) ")
                    } else {
                        sentence += " \(character)"
                    }
                }
                extra = true
            }
            if random.chance(8) {
                sentence += "\(random.pick(["\u{2026}", "...", " \u{2026}"])) \(random.pick(fillers))"
                extra = true
            }
            if random.chance(15) {
                sentence =
                    random.chance(50) ? "\(random.pick(fillers)), \(sentence)" : "\(sentence), \(random.pick(fillers))"
                extra = true
            }
            if random.chance(20) {
                let marker = random.pick(markers)
                switch random.next(4) {
                case 0: sentence = "\(marker) \(sentence)"
                case 1: sentence = "\(sentence) \(marker)"
                case 2: sentence = "\(marker) \(random.pick(fillers)), \(sentence)"
                default: sentence = "\(sentence), \(marker) \(random.pick(fillers))"
                }
                extra = true
            }
            if random.chance(15) {
                sentence = random.chance(50) ? "\(otherNumber()), \(sentence)" : "\(sentence), \(otherNumber())"
                extra = true
            }

            // Other sentences: markers, other numbers, the same field said again, its words.
            var before: [String] = []
            var after: [String] = []
            func place(_ text: String) {
                if random.chance(50) { before.append(text) } else { after.append(text) }
            }
            if random.chance(40) { place(markerClause()) }
            if random.chance(40) { place(otherNumber()) }
            if random.chance(15) {
                // A character outside the allowlist in another sentence: at its start or end it
                // blocks the sentence beside it too.
                let character = random.pick(outside)
                let filler = random.pick(fillers)
                switch random.next(3) {
                case 0: place(character + filler)
                case 1: place(filler + character)
                default: place(filler.replacingOccurrences(of: " ", with: " \(character) "))
                }
            }
            let repeated = random.chance(20)
            if repeated {
                let again = Self.randomReading(sameField: reading.field, &random).phrase
                place(
                    random.chance(50)
                        ? again.replacingOccurrences(of: " ", with: random.pick(["-", "\u{2013}", "/"])) : again)
            }
            let mentioned = random.chance(12)
            if mentioned {
                var word = random.pick(Self.fieldMentions[reading.field]!)
                if random.chance(50) {
                    // A contraction or possessive: "motor's", "wind\u{2019}ll".
                    word += random.pick(["'s", "\u{2019}s", "\u{2018}ll", "\u{02BC}d", "'re", "\u{2019}ve"])
                }
                place(random.chance(50) ? "\(word) noted" : "\(word), correction")
            }

            var transcript = ""
            var endBefore = ""
            for text in before {
                let separator = end()
                transcript += text + separator
                endBefore = pointsAtEnd(text) + separator
            }
            transcript += sentence
            let lastEnds = ["?", "!?", "...?", "\u{2026}", "?!", "!!", "..."]
            let endAfter =
                !after.isEmpty ? end() : random.chance(65) ? random.pick(["", ".", "!"]) : random.pick(lastEnds)
            transcript += endAfter + after.map { $0 + random.pick(ends) }.joined()
            let question = endAfter.contains("?")
            // A line break is a blocking mark too, never an end.
            let ellipsisBeside =
                hasEllipsis(endBefore) || hasEllipsis(pointsAtEnd(sentence) + endAfter) || endBefore.contains("\n")
                || endAfter.contains("\n")
                || (before.last.map(endsBlocked) ?? false) || (after.first.map(startsBlocked) ?? false)

            // "!!", "?!", "..": the sentence ends with more than its one end mark.
            let compoundEnd = (pointsAtEnd(sentence) + endAfter).filter { ".!?;".contains($0) }.count > 1

            let fills = !extra && !repeated && !question && !mentioned && !ellipsisBeside && !compoundEnd
            let entry = VoyageLogExtraction.draft(transcript: transcript, time: 1_000)
            if fills {
                filledCount += 1
                #expect(entry.fields.isClose(to: reading.fields), "\(transcript) read \(entry.fields)")
                #expect(entry.unconfirmed == [reading.field], "\(transcript)")
            } else {
                #expect(!entry.fields.filled.contains(reading.field), "\(transcript) read \(entry.fields)")
            }
            if entry.fields.filled.contains(reading.field) {
                // The round trip: what was said is a form of what was read.
                let forms = VoyageLogExtraction.surfaceForms(reading.said)
                #expect(forms.contains(Self.asSaid(sentence + endAfter)), "\(transcript)")
            }
            // Nothing spoken is lost.
            #expect(entry.transcript == transcript)
            #expect(entry.text == transcript.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        // Both outcomes are exercised.
        #expect(filledCount > 100 && filledCount < 900, "\(filledCount) filled")
    }

    /// A sentence folded only as the round trip allows: A–Z to a–z, apostrophes to "'",
    /// trimmed, runs of spaces to one, and its end mark dropped when it ends in exactly one.
    static func asSaid(_ text: String) -> String {
        var said = ""
        for character in text {
            if "\u{2019}\u{2018}\u{02BC}".contains(character) {
                said.append("'")
            } else if let ascii = character.asciiValue, (65...90).contains(ascii) {
                said.append(Character(Unicode.Scalar(ascii + 32)))
            } else {
                said.append(character)
            }
        }
        said = said.trimmingCharacters(in: CharacterSet(charactersIn: " "))
        while said.contains("  ") { said = said.replacingOccurrences(of: "  ", with: " ") }
        if said.reversed().prefix(while: { ".!?;".contains($0) }).count == 1 { said.removeLast() }
        return said
    }

    /// Another phrase for the same field, in any spelling and with any value.
    static func randomReading(sameField field: VoyageLogField, _ random: inout Generator) -> SaidReading {
        while true {
            let reading = randomReading(&random)
            if reading.field == field { return reading }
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

extension VoyageLogFields {
    /// The fields that hold a value.
    fileprivate var filled: Set<VoyageLogField> { Set(VoyageLogField.allCases.filter(has)) }

    /// Equal, with numbers compared within a micro-unit.
    fileprivate func isClose(to other: VoyageLogFields) -> Bool {
        func close(_ a: Double?, _ b: Double?) -> Bool {
            switch (a, b) {
            case (nil, nil): true
            case (let a?, let b?): a.isClose(to: b)
            default: false
            }
        }
        return close(windSpeed, other.windSpeed) && windBeaufort == other.windBeaufort
            && close(windDirection, other.windDirection) && close(barometer, other.barometer) && sails == other.sails
            && reefs == other.reefs && engineOn == other.engineOn && close(course, other.course)
            && close(speed, other.speed) && seaState == other.seaState
    }
}
