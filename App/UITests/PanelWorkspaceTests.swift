import UIKit
import XCTest

final class PanelWorkspaceTests: XCTestCase {
    @MainActor
    func testArrangeGroupFloatAndRestore() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            return XCTFail("No playable demo project")
        }
        let layout = app.buttons["Layout"]
        layout.tap()
        app.buttons["Restore layout"].tap()
        let clip = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(clip.waitForExistence(timeout: 5))
        if !clip.isSelected { clip.tap() }
        app.buttons["Effects"].tap()
        layout.tap()
        app.buttons["Arrange panels"].tap()

        let controls = app.buttons["Effect Controls"]
        let effects = app.buttons["Effects"]
        XCTAssertTrue(controls.waitForExistence(timeout: 4))
        XCTAssertGreaterThan(controls.frame.minX, effects.frame.maxX)
        app.buttons["Effect Controls panel menu"].tap()
        app.buttons["Move to Left"].tap()
        XCTAssertTrue(controls.isSelected)
        XCTAssertEqual(effects.frame.midY, controls.frame.midY, accuracy: 3)
        app.buttons["Effect Controls panel menu"].tap()
        app.buttons["Float Effect Controls"].tap()
        let dock = app.buttons["Dock Effect Controls"]
        XCTAssertTrue(dock.waitForExistence(timeout: 3))
        let title = app.descendants(matching: .any)["Move floating Effect Controls"].firstMatch
        let point = title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let originalX = dock.frame.midX
        point.press(forDuration: 0.1, thenDragTo: point.withOffset(CGVector(dx: -120, dy: 50)))
        XCTAssertLessThan(dock.frame.midX, originalX - 40)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Floating Effect Controls over the timeline workspace"
        shot.lifetime = .keepAlways
        add(shot)
        dock.tap()
        XCTAssertTrue(controls.waitForExistence(timeout: 3))
        app.buttons["Effect Controls panel menu"].tap()
        app.buttons["Restore layout"].tap()
        XCTAssertFalse(app.buttons["Project panel menu"].exists)
        XCTAssertTrue(layout.exists)
    }
}
