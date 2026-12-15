import XCTest

final class LinkedClipTests: XCTestCase {
    @MainActor
    func testChooseAudioPartner() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            XCTFail("No playable demo project")
            return
        }

        // Splitting both tracks near the start gives Red and Tone the same duration.
        let timeline = app.scrollViews["editor.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        let from = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.1))
        from.press(forDuration: 0.1, thenDragTo: from.withOffset(CGVector(dx: -72, dy: 0)),
                   withVelocity: .slow, thenHoldForDuration: 0.3)
        app.buttons["Split at playhead"].tap()
        let reds = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'editor.clip.' AND label BEGINSWITH 'Red,'"))
        XCTAssertTrue(reds.element(boundBy: 1).waitForExistence(timeout: 3))
        guard let first = reds.allElementsBoundByIndex.min(by: { $0.frame.minX < $1.frame.minX }) else {
            XCTFail("Missing split video")
            return
        }
        first.tap()
        let link = app.buttons["timeline.link"]
        XCTAssertTrue(link.waitForExistence(timeout: 3))
        link.tap()
        let tone = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'link.choice.' AND label CONTAINS 'Tone'")).firstMatch
        XCTAssertTrue(tone.waitForExistence(timeout: 3))
        let confirm = app.buttons["Link"]
        XCTAssertFalse(confirm.isEnabled)
        tone.tap()
        XCTAssertTrue(tone.isSelected)
        let picker = XCTAttachment(screenshot: app.screenshot())
        picker.name = "Link a video clip and a sound clip"
        picker.lifetime = .keepAlways
        add(picker)

        XCTAssertTrue(confirm.isEnabled)
        confirm.tap()
        let linked = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == 'Unlink clips'"), object: link)
        XCTAssertEqual(XCTWaiter.wait(for: [linked], timeout: 5), .completed)
        let pair = XCTAttachment(screenshot: app.screenshot())
        pair.name = "Linked selection on the timeline"
        pair.lifetime = .keepAlways
        add(pair)
        link.tap()
        XCTAssertEqual(link.label, "Link clips")
        app.buttons["Undo"].tap()
        XCTAssertEqual(link.label, "Unlink clips")
    }
}
