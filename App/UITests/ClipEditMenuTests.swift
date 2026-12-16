import UIKit
import XCTest

final class ClipEditMenuTests: XCTestCase {
    @MainActor
    func testClipActionsInBothOrientations() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let previous = device.orientation
        device.orientation = .portrait
        defer { device.orientation = previous }

        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryM"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["timeline.edit"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        checkActions(in: app, name: "Portrait")
        device.orientation = .landscapeLeft
        checkActions(in: app, name: "Landscape")
    }

    @MainActor
    private func checkActions(in app: XCUIApplication, name: String) {
        let edit = app.buttons["timeline.edit"]
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND hittable == true"),
                                                object: edit)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 5), .completed)
        let width = app.scrollViews["editor.timeline"].frame.width
            + app.buttons["Trim tool"].frame.width + app.buttons["Add marker"].frame.width
        let reserved: CGFloat = app.buttons["timeline.multiselect"].exists ? 44 : 0
        let desktop = UIDevice.current.userInterfaceIdiom == .pad && width - reserved >= 980
        let strip = app.scrollViews["editor.tools"]
        if desktop {
            XCTAssertTrue(app.buttons["timeline.tool.Select"].waitForHittable())
            XCTAssertTrue(strip.exists)
        }
        // The six trim tools share this row. Only surface clipboard buttons
        // when all four fit beside the fixed controls, otherwise verify them in Clips.
        let inline = desktop ? strip.frame.width >= 864 : width - reserved >= 980
        XCTAssertEqual(edit.label, inline ? "More clip actions" : "Clip actions")
        XCTAssertEqual(app.buttons.matching(identifier: "timeline.edit").count, 1)
        XCTAssertFalse(app.buttons["Edit clips"].exists)
        XCTAssertEqual(edit.frame.midY, app.buttons["Split at playhead"].frame.midY, accuracy: 2)
        XCTAssertGreaterThanOrEqual(edit.frame.width, 44)
        XCTAssertGreaterThanOrEqual(edit.frame.height, 44)
        checkQuickActions(in: app, count: inline ? 1 : 0)
        capture("\(name) clip tools", in: app)

        edit.tap()
        let select = app.buttons["clips.edit.selectAll"]
        XCTAssertTrue(select.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["clips.edit.pasteInsert"].exists)
        if !inline { checkQuickActions(in: app, count: 1) }
        select.tap()
        XCTAssertTrue(select.waitForNonExistence(timeout: 5))

        // Only change the demo project. Copy, Cut and Paste would touch the system clipboard.
        if inline { checkSelection(in: app) }
        edit.tap()
        let group = app.buttons["clips.edit.group"]
        let ungroup = app.buttons["clips.edit.ungroup"]
        XCTAssertTrue(group.waitForExistence(timeout: 5))
        XCTAssertTrue(group.isEnabled)
        XCTAssertFalse(ungroup.isEnabled)
        if !inline { checkSelection(in: app) }
        capture("\(name) clip actions", in: app)
        group.tap()
        let undo = app.buttons["Undo"]
        let grouped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                                object: undo)
        XCTAssertEqual(XCTWaiter.wait(for: [grouped], timeout: 5), .completed)
        edit.tap()
        XCTAssertTrue(ungroup.waitForExistence(timeout: 5))
        XCTAssertTrue(ungroup.isEnabled)
        let close = app.buttons["Close clip actions"]
        XCTAssertTrue(close.waitForHittable())
        // The sheet can be hittable a few frames before the animation ends.
        let presented = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            let bounds = close.frame
            return min(bounds.width, bounds.height) >= 44 - CGFloat(2048).ulp
        }, object: close)
        XCTAssertEqual(XCTWaiter.wait(for: [presented], timeout: 5), .completed, close.debugDescription)
        assertMinimumTouchTarget(close)
        XCTAssertGreaterThanOrEqual(close.frame.minY, app.windows.firstMatch.frame.minY)
        close.tap()
        XCTAssertTrue(ungroup.waitForNonExistence(timeout: 5))
        undo.tap()
        XCTAssertFalse(undo.isEnabled)
    }

    @MainActor
    private func checkQuickActions(in app: XCUIApplication, count: Int) {
        for id in ["edit.copy", "edit.cut", "media.paste", "edit.duplicate"] {
            XCTAssertEqual(app.buttons.matching(identifier: "clips.\(id)").count, count, id)
        }
        XCTAssertFalse(app.buttons["clips.edit.pasteInsert"].exists)
        XCTAssertFalse(app.buttons["clips.edit.paste"].exists)
    }

    @MainActor
    private func checkSelection(in app: XCUIApplication) {
        for id in ["copy", "cut", "duplicate"] {
            XCTAssertTrue(app.buttons["clips.edit.\(id)"].isEnabled, id)
        }
    }

    @MainActor
    private func capture(_ name: String, in app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
