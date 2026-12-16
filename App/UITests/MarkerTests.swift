import XCTest

final class MarkerTests: XCTestCase {
    @MainActor
    func testDemoMarkerEditingAndNavigation() {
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
        let addMarker = app.buttons["Add marker"]
        addMarker.tap()
        let markers = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'timeline.marker.'"))
        let first = markers.firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        first.tap()
        let field = app.textFields["Marker name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Beat")
        let picker = app.descendants(matching: .any)["marker.colour"].firstMatch
        XCTAssertTrue(picker.waitForHittable())
        picker.tap()
        app.descendants(matching: .any)["Orange"].firstMatch.tap()
        let sheet = XCTAttachment(screenshot: app.screenshot())
        sheet.name = "Marker name and colour"
        sheet.lifetime = .keepAlways
        add(sheet)
        app.buttons["Done"].firstMatch.tap()
        let renamed = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Beat, orange'")).firstMatch
        XCTAssertTrue(renamed.waitForExistence(timeout: 5))

        let clock = app.staticTexts["editor.timecode"]
        let start = clock.value as? String
        let timeline = app.scrollViews["editor.timeline"]
        let finger = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.1))
        finger.press(forDuration: 0.1, thenDragTo: finger.withOffset(CGVector(dx: -100, dy: 0)),
                     withVelocity: .slow, thenHoldForDuration: 0.3)
        let later = clock.value as? String
        XCTAssertNotEqual(start, later)
        addMarker.tap()
        let previous = app.buttons["Previous marker"]
        let next = app.buttons["Next marker"]
        previous.tap()
        XCTAssertEqual(clock.value as? String, start)
        XCTAssertFalse(previous.isEnabled)
        XCTAssertTrue(next.isEnabled)
        next.tap()
        XCTAssertEqual(clock.value as? String, later)
        XCTAssertTrue(previous.isEnabled)
        XCTAssertFalse(next.isEnabled)
        let play = app.buttons["editor.play"]
        let undo = app.buttons["editor.undo"]
        XCTAssertTrue(play.waitForHittable())
        XCTAssertTrue(undo.waitForHittable())
        let strip = app.scrollViews["editor.transportScroll"]
        if strip.exists {
            let playFrame = play.frame
            let undoFrame = undo.frame
            strip.swipeLeft()
            XCTAssertEqual(play.frame, playFrame)
            XCTAssertEqual(undo.frame, undoFrame)
            XCTAssertTrue(play.isHittable)
            XCTAssertTrue(undo.isHittable)
        }
        let ruler = XCTAttachment(screenshot: app.screenshot())
        ruler.name = "Two markers and navigation"
        ruler.lifetime = .keepAlways
        add(ruler)

        renamed.tap()
        app.buttons["Delete marker"].tap()
        XCTAssertTrue(renamed.waitForNonExistence(timeout: 4))
        app.buttons["Undo"].tap()
        XCTAssertTrue(renamed.waitForExistence(timeout: 4))
    }
}
