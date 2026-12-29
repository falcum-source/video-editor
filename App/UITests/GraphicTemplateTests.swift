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
        XCTAssertTrue(app.buttons["Add template"].appears(within: 5))
        let star = app.buttons["template.favorite"]
        XCTAssertTrue(star.waitForHittable())
        let oldLabel = star.label
        star.tap()
        let changed = NSPredicate(format: "label != %@", oldLabel)
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: changed, object: star)], timeout: 3),
                       .completed)
        star.tap()
        let play = app.buttons["template.play"]
        let position = app.sliders["template.position"]
        XCTAssertTrue(play.waitForHittable())
        assertMinimumTouchTarget(play)
        let posterTime = position.value as? String
        XCTAssertNotNil(posterTime)
        play.tap()
        let playing = NSPredicate(format: "label == 'Pause template preview'")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: playing, object: play)], timeout: 3),
                       .completed)
        position.adjust(toNormalizedSliderPosition: 0.72)
        XCTAssertEqual(play.label, "Play template preview")
        XCTAssertNotEqual(position.value as? String, posterTime)
        let previewOptions = app.buttons["template.previewOptions"]
        XCTAssertTrue(previewOptions.isHittable)
        assertMinimumTouchTarget(previewOptions)
        capture(app, "Scrub the selected template before adding")
        if !together.isHittable { app.swipeUp() }
        XCTAssertTrue(together.appears(within: 5))
        together.tap()
        capture(app, "Lower third settings")
        app.buttons["Add template"].tap()

        let added = NSPredicate(format: "identifier BEGINSWITH 'editor.clip.' AND label BEGINSWITH 'Lower third,'")
        let clip = app.buttons.matching(added).firstMatch
        XCTAssertTrue(clip.appears(within: 5))
        XCTAssertTrue(clip.isSelected)
        app.buttons["Undo"].tap()
        XCTAssertFalse(clip.exists)
    }

    @MainActor
    func testFindScoreboardByTagAndEditScore() {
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
        let search = app.textFields["Search templates"]
        XCTAssertTrue(search.appears(within: 5))
        search.tap()
        search.typeText("teams\n")
        let board = app.buttons["Scoreboard"]
        XCTAssertTrue(board.appears(within: 5))
        XCTAssertFalse(app.buttons["Lower third"].exists)
        capture(app, "Scoreboard tag search")
        board.tap()
        let score = app.textFields["template.field.score1"]
        XCTAssertTrue(score.appears(within: 5))
        if !score.isHittable { app.swipeUp() }
        XCTAssertTrue(score.waitForHittable())
        XCTAssertEqual(score.value as? String, "3")
        let clear = app.buttons["template.clear.score1"]
        XCTAssertTrue(clear.waitForHittable())
        XCTAssertEqual(clear.label, "Clear Left score")
        assertMinimumTouchTarget(clear)
        XCTAssertFalse(clear.frame.intersects(score.frame))
        capture(app, "Replace a score before opening the keyboard")
        clear.tap()
        XCTAssertTrue(clear.waitForNonExistence(timeout: 5))
        XCTAssertTrue(score.waitForHittable())
        // Clear should focus the same score without a second tap.
        score.typeText("8")
        let updated = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '8'"), object: score)
        XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 5), .completed)
        XCTAssertTrue(clear.waitForHittable())
        capture(app, "Scoreboard custom score")
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
