import UIKit
import XCTest

final class VoiceOverTests: XCTestCase {
    @MainActor
    func testDemoVoiceOverControls() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        app.launch()
        let mic = app.buttons["Voice-over"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: mic)
        guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed else {
            XCTFail("No playable demo project")
            return
        }
        restoreEditorLayout(app)
        if !mic.isHittable { app.scrollViews["editor.tools"].swipeLeft() }
        XCTAssertTrue(mic.waitForHittable())
        mic.tap()
        let record = app.buttons["Record"]
        XCTAssertTrue(record.waitForHittable())
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            let landscape = orientation == .landscapeLeft
            let rotated = NSPredicate { object, _ in
                guard let window = object as? XCUIElement else { return false }
                let size = window.frame.size
                return size.width > 0 && size.height > 0 && (size.width > size.height) == landscape
            }
            let settled = XCTNSPredicateExpectation(predicate: rotated, object: app.windows.firstMatch)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 5), .completed)
            let name = landscape ? "landscape" : "portrait"
            XCTAssertTrue(app.buttons["Back to projects"].waitForHittable(), "Home in \(name)")
            XCTAssertTrue(record.waitForHittable(), "Record in \(name)")
            XCTAssertTrue(app.buttons["Cancel"].waitForHittable(), "Cancel in \(name)")
            XCTAssertTrue(app.progressIndicators["Microphone level"].exists)
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = orientation == .portrait ? "Voice-over portrait" : "Voice-over landscape"
            shot.lifetime = .keepAlways
            add(shot)
        }
        app.buttons["Cancel"].tap()
        XCTAssertTrue(mic.waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Undo"].isEnabled)
        mic.tap()
        XCTAssertTrue(record.waitForHittable())
        app.buttons["Back to projects"].tap()
        XCTAssertTrue(app.buttons["Open Demo"].waitForExistence(timeout: 5))
    }
}
