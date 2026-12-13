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
        waitForLabel(chip("sport", in: app), "All sports")
        XCTAssertEqual(app.buttons.matching(identifier: "logbook.session").count, 3)
        chip("measure", in: app).tap()
        app.buttons["Count"].tap()
        waitForLabel(chip("measure", in: app), "number of sessions")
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
        waitForLabel(chip("measure", in: app), "number of sessions")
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

    /// The period chip corrects what the model misread (#307): "this autumn" read as this
    /// year, and "the last 60 days" read as 30.
    @MainActor
    func testCorrectAMisreadPeriod() {
        let app = launchDemoHistory(extraArguments: ["-demoLogbook", "-logbookQuestions.enabled", "1"])
        openHistory(app)

        ask("How far did I paddle this autumn?", in: app)
        XCTAssertTrue(chip("period", in: app).waitForLabel("This year", timeout: 10), chip("period", in: app).label)
        let sheet = openPeriodEditor(in: app)
        // This year opens as months: pick the season.
        let season =
            app.buttons["logbook.period.season"].exists
            ? app.buttons["logbook.period.season"]
            : app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Season'")).firstMatch
        season.tap()
        app.buttons["Autumn"].tap()
        attachScreenshot("logbook period editor autumn")
        sheet.buttons["Apply"].tap()
        XCTAssertTrue(chip("period", in: app).waitForLabel("Sep–Nov"), chip("period", in: app).label)

        app.navigationBars.firstMatch.buttons.firstMatch.tap()
        ask("Kayak sessions in the last 60 days", in: app)
        XCTAssertTrue(chip("period", in: app).waitForLabel("Last 30 days", timeout: 10), chip("period", in: app).label)
        let daysSheet = openPeriodEditor(in: app)
        let days = app.textFields["logbook.period.days"]
        XCTAssertTrue(days.waitForExistence(timeout: 5), "the days field")
        // Only what the field shows applies: out of range, or empty, Apply is off and says why.
        let apply = daysSheet.buttons["Apply"]
        for typed in ["0", "99999", XCUIKeyboardKey.delete.rawValue] {
            days.doubleTap()  // Select the number shown and type over it.
            days.typeText(typed)
            XCTAssertTrue(apply.waitForEnabled(false), "Apply after \(typed.debugDescription)")
            XCTAssertTrue(
                element("logbook.period.problem", in: app).exists, "the reason, after \(typed.debugDescription)")
        }
        days.typeText("60")
        XCTAssertTrue(apply.waitForEnabled(true), "Apply with 60 days")
        XCTAssertTrue(days.waitForValue("60"), "\(days.value ?? "")")
        attachScreenshot("logbook period editor days")
        daysSheet.buttons["Apply"].tap()
        XCTAssertTrue(chip("period", in: app).waitForLabel("Last 60 days"), chip("period", in: app).label)
        attachScreenshot("logbook corrected period")
    }

    /// Opens the period chip's "Choose Dates…" sheet and returns its navigation bar.
    private func openPeriodEditor(in app: XCUIApplication) -> XCUIElement {
        chip("period", in: app).tap()
        let choose = app.buttons["Choose Dates…"]
        XCTAssertTrue(choose.waitForExistence(timeout: 5), "Choose Dates in the period menu")
        choose.tap()
        let bar = app.navigationBars["Choose Dates"]
        XCTAssertTrue(bar.waitForExistence(timeout: 5), "the period editor")
        return bar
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
    /// Waits for the element to become enabled or not.
    fileprivate func waitForEnabled(_ enabled: Bool, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "isEnabled == %@", NSNumber(value: enabled))
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: self)], timeout: timeout)
            == .completed
    }

    /// Waits for the element's value to become `value`.
    fileprivate func waitForValue(_ value: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "value == %@", value)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: self)], timeout: timeout)
            == .completed
    }

    /// Waits for the element's label to become `label`.
    fileprivate func waitForLabel(_ label: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "label == %@", label)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: self)
        let result = XCTWaiter().wait(for: [expectation], timeout: timeout)
        // A slow first query can use up the wait before XCTest evaluates the updated chip.
        return result == .completed || (result == .timedOut && self.label == label)
    }
}
