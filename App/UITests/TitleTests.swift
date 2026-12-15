import XCTest

final class TitleTests: XCTestCase {
    @MainActor
    func testCreateEditAndUndoTitle() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            XCTFail("No playable demo project")
            return
        }

        app.buttons["Add title"].tap()
        let words = app.textViews["title.text"]
        XCTAssertTrue(words.waitForExistence(timeout: 5))
        words.tap()
        words.typeText("Last train\nTokyo")
        let sheet = XCTAttachment(screenshot: app.screenshot())
        sheet.name = "Multiline title inspector"
        sheet.lifetime = .keepAlways
        add(sheet)
        app.buttons["Done"].firstMatch.tap()

        let title = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'editor.clip.' AND label CONTAINS 'Tokyo'")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertTrue(title.isSelected)
        let timeline = XCTAttachment(screenshot: app.screenshot())
        timeline.name = "Title on the timeline"
        timeline.lifetime = .keepAlways
        add(timeline)

        app.buttons["Effect Controls"].tap()
        app.buttons["Edit title"].tap()
        XCTAssertTrue(words.waitForExistence(timeout: 5))
        words.tap()
        words.typeText("Express")
        app.buttons["Done"].firstMatch.tap()
        app.buttons["Timeline"].tap()
        let edited = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Express'")).firstMatch
        XCTAssertTrue(edited.waitForExistence(timeout: 5))
        app.buttons["Undo"].tap()
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertFalse(edited.exists)
        XCTAssertTrue(app.buttons["Redo"].isEnabled)
    }
}
