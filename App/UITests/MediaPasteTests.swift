import UIKit
import XCTest

final class MediaPasteTests: XCTestCase {
    @MainActor
    func testPasteControlsInTheTimelineAndBrowser() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .portrait
        defer { device.orientation = original }

        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        app.buttons["Show media browser"].tap()

        // Availability depends on the system clipboard. Leave its contents untouched.
        let controls = app.descendants(matching: .any)
        for id in ["timeline.paste", "browser.paste"] {
            XCTAssertTrue(controls[id].waitForExistence(timeout: 5))
            XCTAssertEqual(controls[id].label, "Paste media at playhead")
        }
        app.buttons["Project media"].tap()
        XCTAssertTrue(app.buttons["Project media"].isSelected)
        XCTAssertTrue(controls["browser.paste"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Paste media controls"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Show preview"].tap()
        XCTAssertTrue(controls["browser.paste"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(controls["timeline.paste"].exists)
    }
}
