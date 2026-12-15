import UIKit
import XCTest

final class ClipMotionTests: XCTestCase {
    @MainActor
    func testResizeAndMoveOnPreview() {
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
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 5))
        if !red.isSelected { red.tap() }
        let preview = app.descendants(matching: .any)["motion.preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 4))
        let projectFrame = preview.frame
        XCTAssertEqual(projectFrame.width, projectFrame.height * 16 / 9, accuracy: 2)
        XCTAssertGreaterThanOrEqual(projectFrame.minX, app.windows.firstMatch.frame.minX + 5)
        XCTAssertLessThanOrEqual(projectFrame.maxX, app.windows.firstMatch.frame.maxX - 5)
        app.buttons["Effect Controls"].tap()
        app.buttons["Motion settings"].tap()
        let scale = app.textFields["Scale value"]
        XCTAssertTrue(scale.waitForExistence(timeout: 4))
        scale.tap()
        scale.typeText("60")
        app.buttons["Apply Scale"].tap()
        XCTAssertEqual(scale.value as? String, "60")
        let start = preview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 40, dy: 0)))
        // The clip can move and shrink inside the project without moving the export boundary.
        XCTAssertEqual(preview.frame, projectFrame)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Moved clip and motion fields"
        shot.lifetime = .keepAlways
        add(shot)

        app.buttons["Undo"].tap()
        XCTAssertEqual(scale.value as? String, "60")
        app.buttons["Undo"].tap()
        XCTAssertEqual(scale.value as? String, "100")
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(preview.waitForExistence(timeout: 4))
        let wide = XCTAttachment(screenshot: app.screenshot())
        wide.name = "Clip handles in landscape"
        wide.lifetime = .keepAlways
        add(wide)
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor
    func testCreateDragAndUndoMotionPath() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let orientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = orientation }
        app.launchArguments = ["-demo"]
        app.launch()
        let red = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Red,'")).firstMatch
        XCTAssertTrue(red.waitForExistence(timeout: 30))
        if !red.isSelected { red.tap() }
        app.buttons["Effect Controls"].tap()
        app.buttons["Motion settings"].tap()
        let create = app.buttons["Create motion arc"]
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        create.tap()
        let path = app.switches["motion.path"]
        XCTAssertTrue(path.waitForExistence(timeout: 5))
        let preview = app.descendants(matching: .any)["motion.preview"]
        let start = preview.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        start.press(forDuration: 0.1, thenDragTo: start.withOffset(CGVector(dx: 15, dy: 35)))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Edited motion path with tangents"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Undo"].tap()
        XCTAssertTrue(path.exists)
        app.buttons["Undo"].tap()
        XCTAssertTrue(create.waitForExistence(timeout: 5))
    }
}
