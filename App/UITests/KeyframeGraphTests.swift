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
        XCTAssertTrue(red.appears(within: 5))
        if !red.isSelected { red.tap() }
        app.buttons["Effects"].tap()
        let blur = app.buttons["effect.add.gaussianBlur"]
        XCTAssertTrue(blur.appears(within: 5))
        blur.tap()
        let addKey = app.buttons["Add Radius keyframe"]
        let removeKey = app.buttons["Remove Radius keyframe"]
        scrollInspectorTo(addKey, in: app)
        addKey.tap()
        XCTAssertTrue(removeKey.appears(within: 5))

        app.buttons["Timeline"].tap()
        let timeline = app.scrollViews["editor.timeline"]
        XCTAssertTrue(timeline.appears(within: 5))
        let start = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.15))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: -72, dy: 0)),
                    withVelocity: .slow, thenHoldForDuration: 0.3)
        app.buttons["Effect Controls"].tap()
        XCTAssertTrue(addKey.appears(within: 5))
        let radius = app.sliders["effect.parameter.gaussianBlur.radius"]
        dragInspectorSlider(radius, in: app, from: 0.1, to: 0.6)
        XCTAssertTrue(removeKey.appears(within: 5))
        let options = app.buttons["Radius keyframe options"]
        scrollInspectorTo(options, in: app)
        options.tap()
        let command = NSPredicate(format: "identifier == 'keyframe.graph' OR label == 'Open keyframe graph'")
        let graph = app.descendants(matching: .any).matching(command).firstMatch
        XCTAssertTrue(graph.appears(within: 5))
        graph.tap()
        let plot = app.descendants(matching: .any)["keyframe.graph.plot"].firstMatch
        XCTAssertTrue(plot.appears(within: 5))
        XCTAssertEqual(plot.label, "Value graph")
        capture("Blur radius value graph", in: app)
        let zoom = app.descendants(matching: .any)["keyframe.graph.zoom"].firstMatch
        XCTAssertTrue(zoom.appears(within: 3))
        zoom.tap()
        app.buttons["Frame detail"].tap()
        waitForValue("2 frames", of: zoom)
        let easing = app.descendants(matching: .any)["keyframe.graph.interpolation"].firstMatch
        let initial = easing.value as? String
        easing.tap()
        app.buttons["Easy Ease"].tap()
        waitForValue("Easy Ease", of: easing)
        capture("Frame detail and graph undo", in: app)
        app.buttons["keyframe.graph.undo"].tap()
        waitForValue(initial ?? "Linear", of: easing)
        zoom.tap()
        app.buttons["Fit clip"].tap()
        let speed = app.buttons["keyframe.graph.speed"]
        speed.tap()
        XCTAssertTrue(speed.isSelected)
        XCTAssertEqual(plot.label, "Speed graph")
        capture("Blur radius speed graph", in: app)
        // Reflow the graph in place. The same key, mode and tools must
        // remain available after rotating a medium-height sheet.
        if UIDevice.current.userInterfaceIdiom == .phone { device.orientation = .landscapeLeft }
        let close = app.buttons["Close keyframe graph"]
        XCTAssertTrue(close.waitForHittable())
        XCTAssertTrue(speed.isSelected)
        XCTAssertEqual(plot.label, "Speed graph")
        XCTAssertGreaterThanOrEqual(plot.frame.height, 100)
        for item in [speed, close, zoom, easing] {
            XCTAssertTrue(item.waitForHittable())
            assertMinimumTouchTarget(item)
            XCTAssertFalse(plot.frame.intersects(item.frame.insetBy(dx: 1, dy: 1)))
        }
        capture("Graph controls after reflow", in: app)
        close.tap()
        XCTAssertTrue(speed.waitForNonExistence(timeout: 5))
    }

    @MainActor
    private func waitForValue(_ value: String, of control: XCUIElement, line: UInt = #line) {
        let expected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: control)
        XCTAssertEqual(XCTWaiter.wait(for: [expected], timeout: 4), .completed, line: line)
    }

    @MainActor
    private func capture(_ name: String, in app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
