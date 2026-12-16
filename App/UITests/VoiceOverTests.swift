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
        if !mic.isHittable { app.scrollViews["editor.tools"].swipeLeft() }
        XCTAssertTrue(mic.waitForHittable())
        mic.tap()
        let record = app.buttons["Record"]
        XCTAssertTrue(record.waitForExistence(timeout: 4))
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            let home = app.buttons["Back to projects"]
            XCTAssertTrue(home.isEnabled && home.isHittable)
            XCTAssertTrue(record.isHittable)
            XCTAssertTrue(app.buttons["Cancel"].isHittable)
            XCTAssertTrue(app.progressIndicators["Microphone level"].exists)
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = orientation == .portrait ? "Voice-over portrait" : "Voice-over landscape"
            shot.lifetime = .keepAlways
            add(shot)
        }
        app.buttons["Cancel"].tap()
        XCTAssertTrue(mic.waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Undo"].isEnabled)
    }
}
