import XCTest

/// Voyage log entries (#292), typed and spoken. Spoken entries use the app's fake speech
/// (`MADEGOOD_TEST_VOICE`) and the real grammar, so the test needs no microphone.
final class PhoneVoyageLogUITests: XCTestCase {
    #if DEBUG
        @MainActor func testTypedEntryIsSavedAndListed() {
            continueAfterFailure = false
            let app = launchWithVoyage()
            let type = app.buttons["voyage.log.type"]
            scrollTo(type, in: app)
            type.tap()

            let note = element("voyage.log.note", in: app)
            XCTAssertTrue(note.waitForExistence(timeout: 10))
            XCTAssertFalse(app.staticTexts["voyage.log.transcript"].exists)
            note.tap()
            note.typeText("Left the mooring")
            let wind = app.textFields["voyage.log.windSpeed"]
            wind.tap()
            wind.typeText("12")
            app.buttons["Save"].tap()

            let entry = app.buttons["voyage.log.entry"]
            XCTAssertTrue(entry.waitForExistence(timeout: 10))
            XCTAssertTrue(entry.label.contains("Left the mooring"), entry.label)
            XCTAssertTrue(entry.label.contains("Wind 12.0 kn"), entry.label)
        }

        /// #122: one-tap entries save at once, the engine button flips, and Undo removes the last.
        @MainActor func testOneTapEntriesSaveAtOnceAndUndo() {
            continueAfterFailure = false
            let app = launchWithVoyage()
            let engineOn = app.buttons["voyage.log.quick.engineOn"]
            scrollTo(engineOn, in: app)
            engineOn.tap()

            let logged = app.staticTexts["voyage.log.quick.logged"]
            XCTAssertTrue(logged.waitForExistence(timeout: 10))
            XCTAssertEqual(logged.label, "Logged: Engine on")
            XCTAssertTrue(app.buttons["voyage.log.quick.engineOff"].exists)
            XCTAssertFalse(app.buttons["voyage.log.quick.engineOn"].exists)
            let reef = app.buttons["voyage.log.quick.reef"]
            reef.tap()
            let reefLogged = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label == %@", "Logged: 1 reef"), object: logged)
            XCTAssertEqual(XCTWaiter().wait(for: [reefLogged], timeout: 10), .completed, logged.label)
            let hourly = element("voyage.log.hourly", in: app)
            scrollTo(hourly, in: app)
            XCTAssertEqual(hourly.value as? String, "1")

            // The entries are below the voice controls.
            let entries = app.buttons.matching(identifier: "voyage.log.entry")
            let entry = entries.firstMatch
            scrollTo(entry, in: app)
            XCTAssertEqual(entries.count, 2)
            XCTAssertTrue(entries.element(boundBy: 1).label.contains("Engine on"), entries.element(boundBy: 1).label)
            attachDiagnostics("one-tap entries", app: app)

            let undo = app.buttons["voyage.log.quick.undo"]
            scrollTo(undo, in: app, unloaded: .above)
            undo.tap()
            XCTAssertFalse(logged.waitForExistence(timeout: 2))
            scrollTo(entry, in: app)
            XCTAssertEqual(entries.count, 1)
            XCTAssertTrue(entry.label.contains("Engine on"), entry.label)
        }

        @MainActor func testSpokenEntryIsReviewedBeforeSaving() {
            continueAfterFailure = false
            let app = launchWithVoyage(voice: [
                "MADEGOOD_TEST_VOICE": "ready",
                "MADEGOOD_TEST_VOICE_TRANSCRIPT": "Wind 15 knots from southwest. Barometer 1012. Gusts 20",
            ])
            let speak = element("voyage.log.speak", in: app)
            scrollTo(speak, in: app)
            speak.press(forDuration: 1.5)

            let transcript = app.staticTexts["voyage.log.transcript"]
            XCTAssertTrue(transcript.waitForExistence(timeout: 10))
            XCTAssertEqual(transcript.label, "Wind 15 knots from southwest. Barometer 1012. Gusts 20")
            // Readings read from speech wait for confirmation; nothing spoken is lost: the note
            // starts as the transcript.
            XCTAssertEqual(
                element("voyage.log.note", in: app).value as? String,
                "Wind 15 knots from southwest. Barometer 1012. Gusts 20")
            XCTAssertTrue(element("voyage.log.unconfirmed.windSpeed", in: app).exists)
            XCTAssertEqual(app.textFields["voyage.log.windSpeed"].value as? String, "15")
            app.buttons["voyage.log.confirm.windSpeed"].tap()
            XCTAssertFalse(element("voyage.log.unconfirmed.windSpeed", in: app).exists)

            let barometer = app.textFields["voyage.log.barometer"]
            scrollTo(barometer, in: app)
            XCTAssertEqual(barometer.value as? String, "1012")
            let barometerUnconfirmed = element("voyage.log.unconfirmed.barometer", in: app)
            scrollTo(barometerUnconfirmed, in: app)
            XCTAssertTrue(barometerUnconfirmed.exists)

            // The barometer and direction are still unconfirmed, so Save explains instead.
            app.buttons["Save"].tap()
            let problem = element("voyage.log.problem", in: app)
            scrollTo(problem, in: app)
            XCTAssertTrue(problem.label.contains("Unconfirmed"), problem.label)
            XCTAssertFalse(app.buttons["voyage.log.entry"].exists)

            let confirmAll = app.buttons["voyage.log.confirmAllBySave"]
            scrollTo(confirmAll, in: app)
            confirmAll.tap()
            XCTAssertFalse(confirmAll.exists)
            app.buttons["Save"].tap()

            let entry = app.buttons["voyage.log.entry"]
            scrollTo(entry, in: app)
            XCTAssertTrue(entry.label.contains("1012 hPa"), entry.label)
            XCTAssertTrue(entry.label.contains("Gusts 20"), entry.label)
            XCTAssertFalse(entry.label.contains("Unconfirmed readings"), entry.label)
        }

        /// A hedged reading is not one of the grammar's phrases: only the transcript is saved.
        @MainActor func testWithoutAFixedPhraseOnlyTheTranscriptIsSaved() {
            continueAfterFailure = false
            let app = launchWithVoyage(voice: [
                "MADEGOOD_TEST_VOICE": "ready", "MADEGOOD_TEST_VOICE_TRANSCRIPT": "Wind about 15 knots, saw dolphins",
            ])
            let speak = element("voyage.log.speak", in: app)
            scrollTo(speak, in: app)
            speak.press(forDuration: 1.5)

            XCTAssertTrue(app.staticTexts["voyage.log.transcript"].waitForExistence(timeout: 10))
            XCTAssertFalse(app.buttons["voyage.log.confirmAll"].exists)
            XCTAssertEqual(app.textFields["voyage.log.windSpeed"].value as? String, "Speed")
            app.buttons["Save"].tap()
            let entry = app.buttons["voyage.log.entry"]
            scrollTo(entry, in: app)
            XCTAssertTrue(entry.label.contains("Wind about 15 knots, saw dolphins"), entry.label)
        }

        @MainActor func testWithoutTheMicrophoneTheEntryIsTyped() {
            continueAfterFailure = false
            let app = launchWithVoyage(voice: ["MADEGOOD_TEST_VOICE": "microphoneDenied"])
            let speak = element("voyage.log.speak", in: app)
            scrollTo(speak, in: app)
            speak.press(forDuration: 1.5)

            let message = element("voyage.log.editorMessage", in: app)
            XCTAssertTrue(message.waitForExistence(timeout: 10))
            XCTAssertTrue(message.label.contains("Microphone access is off"), message.label)
            XCTAssertTrue(element("voyage.log.note", in: app).exists)
            XCTAssertFalse(app.staticTexts["voyage.log.transcript"].exists)
            app.buttons["Cancel"].tap()
            XCTAssertFalse(app.buttons["voyage.log.entry"].exists)
        }

        @MainActor private func launchWithVoyage(voice: [String: String] = [:]) -> XCUIApplication {
            let app = XCUIApplication()
            app.launchArguments = ["-resetSettings"]
            app.launchEnvironment["MADEGOOD_TEST_VOYAGES"] = UUID().uuidString
            app.launchEnvironment.merge(voice) { _, new in new }
            launchFresh(app)
            let tab = app.tabBars.buttons["Voyages"]
            XCTAssertTrue(tab.waitForExistence(timeout: 15))
            tab.tap()
            app.buttons["New Voyage"].tap()
            let form = app.alerts["New Voyage"]
            let field = form.textFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 10))
            field.tap()
            field.typeText("Synthetic passage \(UUID().uuidString.prefix(8))")
            form.buttons["Create"].tap()
            XCTAssertTrue(app.buttons["Start Leg"].waitForExistence(timeout: 10))
            return app
        }
    #endif
}
