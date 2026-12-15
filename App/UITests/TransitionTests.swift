import XCTest

final class TransitionTests: XCTestCase {
    @MainActor
    func testDemoTransition() {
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
        let timeline = app.scrollViews["editor.timeline"]
        let start = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.80, dy: 0.1))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: -125, dy: 0)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        let cut = app.buttons.matching(NSPredicate(format: "label == 'Transition into Green'")).firstMatch
        XCTAssertTrue(cut.waitForExistence(timeout: 4))
        cut.tap()
        let apply = app.buttons["Apply"]
        XCTAssertTrue(apply.waitForExistence(timeout: 3))
        let wipe = app.buttons["Wipe left"]
        XCTAssertTrue(wipe.isHittable)
        wipe.tap()
        XCTAssertTrue(wipe.isSelected)
        XCTAssertTrue(app.sliders["Transition length"].isHittable)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Transition length and style"
        shot.lifetime = .keepAlways
        add(shot)
        apply.tap()
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH 'Wipe left'"),
                                                object: cut)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 4), .completed)
        cut.tap()
        let remove = app.buttons["Remove transition"]
        XCTAssertTrue(remove.waitForExistence(timeout: 3))
        XCTAssertTrue(remove.isHittable)
        XCTAssertTrue(wipe.isSelected)
        remove.tap()
        XCTAssertTrue(app.buttons["Undo"].waitForExistence(timeout: 4))
        app.buttons["Undo"].tap()
        XCTAssertTrue((cut.value as? String)?.hasPrefix("Wipe left") == true)
    }
}
