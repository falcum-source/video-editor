import UIKit
import XCTest

final class KeyframeTests: XCTestCase {
    @MainActor
    func testClipAndEffectDiamonds() {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            XCTFail("No playable demo project")
            return
        }
        restoreEditorLayout(app)
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 4))
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        app.buttons["Motion settings"].tap()
        let addKey = app.buttons["Add Scale keyframe"]
        XCTAssertTrue(addKey.waitForExistence(timeout: 3))
        scrollInspectorTo(addKey, in: app)
        assertMinimumTouchTarget(addKey)
        addKey.tap()
        XCTAssertTrue(app.buttons["Remove Scale keyframe"].waitForExistence(timeout: 3))

        app.buttons["Timeline"].tap()
        let timeline = app.scrollViews["editor.timeline"]
        let start = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.15))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: -72, dy: 0)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        app.buttons["Effect Controls"].tap()
        XCTAssertTrue(addKey.waitForExistence(timeout: 3))
        dragInspectorSlider(app.sliders["Scale"], in: app, from: 0.25, to: 0.5)
        XCTAssertTrue(app.buttons["Remove Scale keyframe"].waitForExistence(timeout: 3))
        let previous = app.buttons["Previous Scale keyframe"]
        scrollInspectorTo(previous, in: app)
        assertMinimumTouchTarget(previous)
        previous.tap()
        let next = app.buttons["Next Scale keyframe"]
        scrollInspectorTo(next, in: app)
        assertMinimumTouchTarget(next)
        next.tap()
        app.buttons["Scale keyframe options"].tap()
        app.descendants(matching: .any)["Hold"].firstMatch.tap()
        app.buttons["Scale keyframe options"].tap()
        let command = NSPredicate(format: "identifier == 'keyframe.times' OR label == 'Go to keyframe'")
        app.descendants(matching: .any).matching(command).firstMatch.tap()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'keyframe.jump.'"))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 3))
        XCTAssertEqual(rows.count, 2)
        app.buttons["All settings"].tap()
        let list = XCTAttachment(screenshot: app.screenshot())
        list.name = "Clip keyframe times"
        list.lifetime = .keepAlways
        self.add(list)
        rows.firstMatch.tap()
        XCTAssertTrue(next.waitForExistence(timeout: 3))
        scrollInspectorTo(next, in: app)
        next.tap()
        app.buttons["Timeline"].tap()
        let timelineShot = XCTAttachment(screenshot: app.screenshot())
        timelineShot.name = "Selected clip keyframes"
        timelineShot.lifetime = .keepAlways
        self.add(timelineShot)

        app.buttons["Effects"].tap()
        app.buttons["effect.add.gaussianBlur"].tap()
        let radius = app.buttons["Add Radius keyframe"]
        scrollInspectorTo(radius, in: app)
        assertMinimumTouchTarget(radius)
        radius.tap()
        let remove = app.buttons["Remove Radius keyframe"]
        XCTAssertTrue(remove.waitForExistence(timeout: 3))
        let controls = XCTAttachment(screenshot: app.screenshot())
        controls.name = "Blur and scale keyframes"
        controls.lifetime = .keepAlways
        self.add(controls)
        remove.tap()
        XCTAssertTrue(app.buttons["Add Radius keyframe"].waitForExistence(timeout: 3))
        undoInspectorEdit(app)
        XCTAssertTrue(remove.waitForExistence(timeout: 3))
    }
}
