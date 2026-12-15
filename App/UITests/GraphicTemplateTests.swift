import XCTest

final class GraphicTemplateTests: XCTestCase {
    @MainActor
    func testBrowseCustomiseAndUndoTemplate() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        app.buttons["Add media"].tap()
        app.buttons["Graphic templates"].tap()
        XCTAssertTrue(app.buttons["Lower third"].waitForExistence(timeout: 5))
        capture(app, "Graphic templates")
        app.buttons["Lower third"].tap()
        let together = app.switches["Keep together as one clip"]
        XCTAssertTrue(app.buttons["Add template"].waitForExistence(timeout: 5))
        if !together.isHittable { app.swipeUp() }
        XCTAssertTrue(together.waitForExistence(timeout: 5))
        together.tap()
        capture(app, "Lower third settings")
        app.buttons["Add template"].tap()

        let added = NSPredicate(format: "identifier BEGINSWITH 'editor.clip.' AND label BEGINSWITH 'Lower third,'")
        let clip = app.buttons.matching(added).firstMatch
        XCTAssertTrue(clip.waitForExistence(timeout: 5))
        XCTAssertTrue(clip.isSelected)
        app.buttons["Undo"].tap()
        XCTAssertFalse(clip.exists)
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
