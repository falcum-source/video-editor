import UIKit
import XCTest

final class TranscriptPanelTests: XCTestCase {
    @MainActor
    func testTranscriptAndPauseSettingsBeforeSpeechAccess() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        defer { device.orientation = original }

        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        app.buttons["Layout"].tap()
        app.buttons["Transcript"].tap()
        XCTAssertTrue(app.buttons["Transcribe"].waitForExistence(timeout: 5))
        let guidance = app.staticTexts["Select words, then choose Assign speaker in Word options to label the voices."]
        XCTAssertTrue(guidance.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Word options"].exists)
        capture(app, "Transcribe timeline")
        app.buttons["Auto censor"].tap()
        XCTAssertTrue(app.buttons["Apply"].waitForExistence(timeout: 5))
        capture(app, "Auto censor review")
        app.buttons["censor.close"].tap()
        app.buttons["Transcript source"].tap()
        app.buttons["Tone"].tap()
        XCTAssertTrue(app.staticTexts["Choose a passage to insert"].waitForExistence(timeout: 5))
        capture(app, "Transcribe source file")
        app.buttons["Remove fillers and pauses"].tap()
        XCTAssertTrue(app.buttons["Preview cuts"].waitForExistence(timeout: 5))
        capture(app, "Review filler words and pauses")
        app.buttons["Close"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Transcribe"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
