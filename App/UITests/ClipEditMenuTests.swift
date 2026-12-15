import UIKit
import XCTest

final class ClipEditMenuTests: XCTestCase {
    @MainActor
    func testSelectAllAndGroupFromEdit() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let previous = device.orientation
        device.orientation = .portrait
        defer { device.orientation = previous }

        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let edit = app.buttons["timeline.edit"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: edit)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        checkTrigger(edit, in: app, name: "Portrait timeline edit button")
        edit.tap()
        let select = app.buttons["clips.edit.selectAll"]
        XCTAssertTrue(select.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["clips.media.paste"].exists)
        XCTAssertTrue(app.buttons["clips.edit.pasteInsert"].exists)
        select.tap()
        XCTAssertTrue(select.waitForNonExistence(timeout: 5))

        // Keep the system clipboard untouched. Grouping and undo only change the demo project.
        edit.tap()
        let group = app.buttons["clips.edit.group"]
        XCTAssertTrue(group.waitForExistence(timeout: 5))
        XCTAssertTrue(group.isEnabled)
        XCTAssertTrue(app.buttons["clips.edit.copy"].isEnabled)
        XCTAssertTrue(app.buttons["clips.edit.cut"].isEnabled)
        XCTAssertTrue(app.buttons["clips.edit.duplicate"].isEnabled)
        XCTAssertFalse(app.buttons["clips.edit.ungroup"].isEnabled)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Edit selected clips"
        shot.lifetime = .keepAlways
        add(shot)
        group.tap()
        let undo = app.buttons["Undo"]
        let grouped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                                object: undo)
        XCTAssertEqual(XCTWaiter.wait(for: [grouped], timeout: 5), .completed)
        edit.tap()
        let ungroup = app.buttons["clips.edit.ungroup"]
        XCTAssertTrue(ungroup.waitForExistence(timeout: 5))
        XCTAssertTrue(ungroup.isEnabled)
        app.buttons["Close clip editing"].tap()
        XCTAssertTrue(ungroup.waitForNonExistence(timeout: 5))
        undo.tap()
        XCTAssertFalse(undo.isEnabled)

        device.orientation = .landscapeLeft
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND hittable == true"), object: edit)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 5), .completed)
        checkTrigger(edit, in: app, name: "Landscape timeline edit button")
        edit.tap()
        let close = app.buttons["Close clip editing"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        close.tap()
    }

    @MainActor
    private func checkTrigger(_ edit: XCUIElement, in app: XCUIApplication, name: String) {
        XCTAssertEqual(edit.label, "Edit clips")
        XCTAssertTrue(edit.isHittable)
        XCTAssertGreaterThanOrEqual(edit.frame.width, 44)
        XCTAssertGreaterThanOrEqual(edit.frame.height, 44)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
