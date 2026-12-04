import XCTest

/// A deleted session waits in History → Recently Deleted, where it can be recovered or
/// deleted for good.
final class PhoneRecentlyDeletedUITests: XCTestCase {
    @MainActor
    func testADeletedSessionCanBeRecoveredThenDeletedForGood() {
        let app = launchDemoHistory(extraArguments: ["-demoOmitMapKit"])
        app.tabBars.buttons["History"].tap()
        XCTAssertTrue(sailingCard(in: app).waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["history.recentlyDeleted"].exists, "nothing deleted yet")

        deleteSailing(in: app)
        let deleted = recentlyDeletedLink(in: app)
        XCTAssertTrue(deleted.exists)
        deleted.tap()
        let row = app.buttons.matching(identifier: "deleted.row").containing(.staticText, identifier: "Sailing")
            .firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertTrue(row.label.contains("30 days"), "row label: \(row.label)")
        attachScreenshot("recently deleted")

        // Tapping the row offers Recover or Delete Permanently. Cancel changes nothing.
        let heading = app.staticTexts["confirmation.title"]
        openChooser(row, in: app)
        app.buttons["deleted.cancel"].tap()
        XCTAssertTrue(heading.waitForNonExistence(timeout: 5), "Cancel didn't close the card")
        XCTAssertTrue(row.exists)

        // Recover: back in History, and Recently Deleted is empty.
        openChooser(row, in: app)
        app.buttons["deleted.recover"].tap()
        XCTAssertTrue(app.staticTexts["No Recently Deleted Sessions"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(sailingCard(in: app).waitForExistence(timeout: 10))

        // Delete it again, then for good: Delete Permanently asks again, and Keep keeps it.
        deleteSailing(in: app)
        recentlyDeletedLink(in: app).tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        openChooser(row, in: app)
        app.buttons["deleted.deletePermanently"].tap()
        let confirm = app.buttons["deleted.confirmDelete"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertEqual(heading.label, "Delete this session permanently?")
        app.buttons["deleted.keep"].tap()
        XCTAssertTrue(heading.waitForNonExistence(timeout: 5), "Keep didn't close the card")
        XCTAssertTrue(row.exists)
        openChooser(row, in: app)
        app.buttons["deleted.deletePermanently"].tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(app.staticTexts["No Recently Deleted Sessions"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.buttons["history.statistics"].waitForExistence(timeout: 5))
        XCTAssertFalse(sailingCard(in: app).exists)
        XCTAssertFalse(app.buttons["history.recentlyDeleted"].exists)
    }

    /// Taps a deleted row and waits for its Recover / Delete Permanently / Cancel card.
    @MainActor
    private func openChooser(_ row: XCUIElement, in app: XCUIApplication) {
        row.tap()
        let heading = app.staticTexts["confirmation.title"]
        XCTAssertTrue(heading.waitForExistence(timeout: 5))
        XCTAssertEqual(heading.label, "Recover this session?")
        for identifier in ["deleted.recover", "deleted.deletePermanently", "deleted.cancel"] {
            XCTAssertTrue(app.buttons[identifier].isHittable, "\(identifier) can't be tapped")
        }
    }

    private func sailingCard(in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(identifier: "session.row").containing(.staticText, identifier: "Sailing").firstMatch
    }

    /// Deletes the sailing session from its detail's ⋯ menu, back to History.
    @MainActor
    private func deleteSailing(in app: XCUIApplication) {
        let card = sailingCard(in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 15))
        card.tap()
        XCTAssertTrue(app.buttons["session.panel.handle"].waitForExistence(timeout: 20))
        openSessionMenu("session.more", in: app)
        app.buttons["session.delete"].tap()
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "It moves to Recently Deleted"))
                .firstMatch.waitForExistence(timeout: 5))
        app.buttons["session.confirmDelete"].tap()
        XCTAssertTrue(app.buttons["history.statistics"].waitForExistence(timeout: 10))
    }

    /// History's last row, scrolled to.
    @MainActor
    private func recentlyDeletedLink(in app: XCUIApplication) -> XCUIElement {
        let link = app.buttons["history.recentlyDeleted"]
        for _ in 0..<8 where !link.isHittable {
            app.swipeUp()
        }
        return link
    }
}
