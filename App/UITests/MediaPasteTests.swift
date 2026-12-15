import UIKit
import XCTest

final class MediaPasteTests: XCTestCase {
    @MainActor
    func testMediaPasteAppearsOnlyInBrowser() {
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
        let paste = controls["browser.paste"]
        XCTAssertTrue(paste.waitForExistence(timeout: 5))
        XCTAssertEqual(paste.label, "Paste media at playhead")
        XCTAssertFalse(controls["timeline.paste"].exists)
        app.buttons["Project media"].tap()
        XCTAssertTrue(app.buttons["Project media"].isSelected)
        XCTAssertTrue(paste.exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Paste media in the browser"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["Show preview"].tap()
        XCTAssertTrue(paste.waitForNonExistence(timeout: 5))
        XCTAssertFalse(controls["timeline.paste"].exists)
    }
}
