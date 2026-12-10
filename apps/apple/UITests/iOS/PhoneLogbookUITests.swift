import XCTest

/// Asking the logbook on the synthetic history, with the fake model (`-demoLogbook`): the
/// setting, the question field, the chips, the answer and its session links, and the
/// unavailable and turned-off states. The real on-device model is never used here.
final class PhoneLogbookUITests: XCTestCase {
    private func openHistory(_ app: XCUIApplication) {
        app.tabBars.buttons["History"].tap()
        // Every demo session is analyzed before answers count all three.
        waitForLabelPrefix(element("history.totals", in: app), "3\u{00A0}sessions\u{00A0}· ")
    }

    private func ask(_ question: String, in app: XCUIApplication) {
        let field = app.searchFields["Ask your logbook"]
        XCTAssertTrue(field.waitForExistence(timeout: 5), "the question field")
        field.tap()
        if let typed = field.value as? String, !typed.isEmpty, typed != "Ask your logbook" {
            field.buttons.firstMatch.tap()  // Clear the last question.
        }
        field.typeText(question + "\n")
    }

    private func chip(_ kind: String, in app: XCUIApplication) -> XCUIElement {
        element("logbook.chip.\(kind)", in: app)
    }

    @MainActor
    func testAskEditAndFollowASessionLink() {
        let app = launchDemoHistory(extraArguments: ["-demoLogbook"])

        // Off until the user turns it on.
        app.tabBars.buttons["History"].tap()
        XCTAssertTrue(app.buttons["session.row"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertFalse(app.searchFields["Ask your logbook"].exists, "no field while the setting is off")
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        let toggle = app.switches["settings.logbookQuestions"]
        setSwitch(toggle, on: true, in: app)

        openHistory(app)
        ask("How far did I paddle?", in: app)
        XCTAssertTrue(element("logbook.answer", in: app).waitForExistence(timeout: 10))
        XCTAssertEqual(chip("sport", in: app).label, "Paddling")
        XCTAssertEqual(chip("measure", in: app).label, "total distance")
        XCTAssertEqual(chip("period", in: app).label, "All time")
        // The one demo paddle: the kayak session.
        XCTAssertEqual(app.buttons.matching(identifier: "logbook.session").count, 1)
        attachScreenshot("logbook total distance")

        // A changed chip answers again: all sports, then a count.
        chip("sport", in: app).tap()
        app.buttons["All sports"].tap()
        XCTAssertTrue(chip("sport", in: app).waitForLabel("All sports"))
        XCTAssertEqual(app.buttons.matching(identifier: "logbook.session").count, 3)
        chip("measure", in: app).tap()
        app.buttons["Count"].tap()
        XCTAssertTrue(chip("measure", in: app).waitForLabel("number of sessions"))
        XCTAssertTrue(
            element("logbook.answer", in: app).label.hasPrefix("3 sessions"), element("logbook.answer", in: app).label)
        attachScreenshot("logbook count")

        // A link opens the session; back, the edited query is still there.
        // The newest of the three is the sailing session.
        app.buttons.matching(identifier: "logbook.session").firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Sailing"].waitForExistence(timeout: 15), "the session opened")
        XCTAssertEqual(
            app.navigationBars["Sailing"].buttons["BackButton"].label, "Logbook", "on top of the answer")
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        XCTAssertTrue(chip("measure", in: app).waitForLabel("number of sessions"))
        XCTAssertEqual(chip("sport", in: app).label, "All sports")
    }

    @MainActor
    func testQuestionsItCantAnswer() {
        let app = launchDemoHistory(extraArguments: ["-demoLogbook", "-logbookQuestions.enabled", "1"])
        openHistory(app)

        // Not one the query can express: no guess.
        ask("Which sail is best?", in: app)
        XCTAssertTrue(element("logbook.cantAnswer", in: app).waitForExistence(timeout: 10))
        XCTAssertFalse(element("logbook.answer", in: app).exists)
        attachScreenshot("logbook cant answer")

        // A personal record (#249): the query is shown, the answer waits for the records.
        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        ask("My fastest 1 km on the SUP this autumn", in: app)
        XCTAssertTrue(element("logbook.cantAnswer", in: app).waitForExistence(timeout: 10))
        XCTAssertEqual(chip("sport", in: app).label, "SUP")
        XCTAssertEqual(chip("measure", in: app).label, "fastest 1 km")
        XCTAssertEqual(chip("period", in: app).label, "Sep–Nov")
        attachScreenshot("logbook record")
    }

    /// Without the model, neither the setting nor the field shows, even when turned on.
    @MainActor
    func testHiddenWhenTheModelIsUnavailable() {
        let app = launchDemoHistory(extraArguments: ["-demoLogbookUnavailable", "-logbookQuestions.enabled", "1"])
        openHistory(app)
        XCTAssertFalse(app.searchFields["Ask your logbook"].exists)
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        app.swipeUp()
        XCTAssertFalse(app.switches["settings.logbookQuestions"].exists)
    }
}

extension XCUIElement {
    /// Waits for the element's label to become `label`.
    fileprivate func waitForLabel(_ label: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "label == %@", label)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: self)], timeout: timeout)
            == .completed
    }
}
