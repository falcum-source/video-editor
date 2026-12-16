import UIKit
import XCTest

final class KeyframeGraphTests: XCTestCase {
    @MainActor
    func testBlurRadiusValueAndSpeedGraphs() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let orientation = device.orientation
        device.orientation = .portrait
        defer { device.orientation = orientation }

        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        restoreEditorLayout(app)
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effects"].tap()
        let blur = app.buttons["effect.add.gaussianBlur"]
        XCTAssertTrue(blur.waitForExistence(timeout: 5))
        blur.tap()
        let addKey = app.buttons["Add Radius keyframe"]
        let removeKey = app.buttons["Remove Radius keyframe"]
        scrollInspectorTo(addKey, in: app)
        addKey.tap()
        XCTAssertTrue(removeKey.waitForExistence(timeout: 5))

        app.buttons["Timeline"].tap()
        let timeline = app.scrollViews["editor.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 5))
        let start = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.15))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: -72, dy: 0)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        app.buttons["Effect Controls"].tap()
        XCTAssertTrue(addKey.waitForExistence(timeout: 5))
        let radius = app.sliders["effect.parameter.gaussianBlur.radius"]
        dragInspectorSlider(radius, in: app, from: 0.1, to: 0.6)
        XCTAssertTrue(removeKey.waitForExistence(timeout: 5))
        let options = app.buttons["Radius keyframe options"]
        scrollInspectorTo(options, in: app)
        options.tap()
        let command = NSPredicate(format: "identifier == 'keyframe.graph' OR label == 'Open keyframe graph'")
        let graph = app.descendants(matching: .any).matching(command).firstMatch
        XCTAssertTrue(graph.waitForExistence(timeout: 5))
        graph.tap()
        let plot = app.descendants(matching: .any)["keyframe.graph.plot"].firstMatch
        XCTAssertTrue(plot.waitForExistence(timeout: 5))
        XCTAssertEqual(plot.label, "Value graph")
        capture("Blur radius value graph", in: app)
        let speed = app.buttons["keyframe.graph.speed"]
        speed.tap()
        XCTAssertTrue(speed.isSelected)
        XCTAssertEqual(plot.label, "Speed graph")
        capture("Blur radius speed graph", in: app)
        app.buttons["Close keyframe graph"].tap()
        XCTAssertTrue(speed.waitForNonExistence(timeout: 5))
    }

    @MainActor
    private func capture(_ name: String, in app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
