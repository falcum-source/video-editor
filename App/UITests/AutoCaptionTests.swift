import UIKit
import XCTest

final class AutoCaptionTests: XCTestCase {
    @MainActor
    private func openDemoCaptions() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let captions = app.buttons["Auto captions"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: captions)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        captions.tap()
        XCTAssertTrue(app.buttons["Generate captions"].waitForExistence(timeout: 5))
        return app
    }

    @MainActor
    func testPrivacySettingAndSpeakerModeWithoutSpeechAccess() {
        let app = openDemoCaptions()
        let privacy = app.switches["captions.onDeviceOnly"]
        let source = app.buttons["captions.source"]
        XCTAssertTrue(privacy.waitForExistence(timeout: 5))
        let initial = privacy.value as? String
        if initial == "0" { privacy.tap() }
        XCTAssertEqual(privacy.value as? String, "1")
        capture("Private timeline transcription", in: app)
        privacy.tap()
        XCTAssertTrue(app.staticTexts["captions.guidance"].label.contains("Apple may process audio"))
        source.tap()
        app.buttons["Detect speakers"].tap()
        XCTAssertFalse(privacy.exists)
        XCTAssertTrue(app.staticTexts["captions.guidance"].label.contains("Speech stays on this device"))
        source.tap()
        app.buttons["Timeline audio"].tap()
        XCTAssertEqual(privacy.value as? String, "0")
        if initial == "1" { privacy.tap() }
    }

    @MainActor
    func testCaptionSourcesBeforeAskingForSpeechAccess() {
        let device = XCUIDevice.shared
        let original = device.orientation
        device.orientation = .portrait
        defer { device.orientation = original }

        let app = openDemoCaptions()
        let source = app.buttons["captions.source"]
        let listen = app.buttons["captions.listen"]
        let language = app.buttons["Spoken language"]
        let generate = app.buttons["Generate captions"]
        XCTAssertEqual(source.value as? String, "Timeline audio")
        XCTAssertEqual(listen.value as? String, "Automatic")
        XCTAssertTrue(language.exists)
        XCTAssertTrue(generate.isEnabled)
        listen.tap()
        let mix = app.buttons["Full mix"]
        XCTAssertTrue(mix.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Automatic"].isEnabled)
        capture("Caption audio track choices", in: app)
        mix.tap()
        XCTAssertEqual(listen.value as? String, "Full mix")

        source.tap()
        let detect = app.buttons["Detect speakers"]
        XCTAssertTrue(detect.waitForExistence(timeout: 5))
        XCTAssertTrue(detect.isEnabled)
        capture("Caption sources and speaker detection availability", in: app)

        detect.tap()
        let detectAndGenerate = app.buttons["Detect & generate captions"]
        XCTAssertTrue(detectAndGenerate.waitForExistence(timeout: 5))
        XCTAssertTrue(detectAndGenerate.isEnabled)
        XCTAssertGreaterThanOrEqual(detectAndGenerate.frame.height, 44)
        let guidance = app.staticTexts["captions.guidance"].label
        XCTAssertTrue(guidance.contains("Experimental"))
        XCTAssertTrue(guidance.contains("Speech stays on this device"))
        XCTAssertEqual(source.value as? String, "Detect speakers")
        XCTAssertFalse(listen.exists)
        XCTAssertTrue(language.exists)
        capture("On-device voice grouping", in: app)
        source.tap()
        app.buttons["Labelled transcript"].tap()
        XCTAssertTrue(language.waitForNonExistence(timeout: 5))
        XCTAssertFalse(detectAndGenerate.exists)
        XCTAssertFalse(listen.exists)
        XCTAssertEqual(source.value as? String, "Labelled transcript")
        XCTAssertTrue(app.staticTexts["captions.guidance"].label.contains("Timeline audio to listen again"))
        capture("Captions from a labelled transcript", in: app)

        // The demo has no transcript. This option should explain why without listening to audio.
        generate.tap()
        let alert = app.alerts["Captions unavailable"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["OK"].tap()
        XCTAssertTrue(generate.waitForExistence(timeout: 5))
        XCTAssertTrue(generate.isEnabled)
        XCTAssertEqual(source.value as? String, "Labelled transcript")

        source.tap()
        app.buttons["Timeline audio"].tap()
        XCTAssertTrue(language.waitForExistence(timeout: 5))
        XCTAssertEqual(listen.value as? String, "Full mix")
        XCTAssertTrue(generate.isEnabled)
        app.buttons["Close"].tap()
    }

    #if DEBUG
    @MainActor
    func testGeneratingTheSameTranscriptTwiceKeepsTheOriginal() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-demoSpeakers"]
        app.launch()
        let button = app.buttons["Auto captions"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: button)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        button.tap()
        app.buttons["captions.source"].tap()
        app.buttons["Detect speakers"].tap()
        XCTAssertTrue(app.buttons["Detect & generate captions"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Spoken language"].exists)
        XCTAssertTrue(app.staticTexts["captions.guidance"].label.contains("Uses saved words"))
        app.buttons["Close"].firstMatch.tap()
        func generate() {
            button.tap()
            app.buttons["captions.source"].tap()
            app.buttons["Labelled transcript"].tap()
            app.buttons["Generate captions"].tap()
        }
        generate()
        XCTAssertTrue(app.buttons["Generate captions"].waitForNonExistence(timeout: 5))
        generate()
        let keep = app.buttons["Keep existing tracks visible"]
        XCTAssertTrue(keep.waitForExistence(timeout: 5))
        capture("Review repeated caption generation", in: app)
        keep.tap()
        let alert = app.alerts["Captions unavailable"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS 'already exist'")).firstMatch.exists)
        alert.buttons["OK"].tap()
    }
    #endif

    @MainActor
    func testDemoCaptionStylesBeforeAskingForSpeechAccess() {
        let device = XCUIDevice.shared
        let original = device.orientation
        let tablet = UIDevice.current.userInterfaceIdiom == .pad
        device.orientation = tablet ? .landscapeLeft : .portrait
        defer { device.orientation = original }

        let app = openDemoCaptions()
        let generate = app.buttons["Generate captions"]
        XCTAssertTrue(app.buttons["Clean"].isSelected)
        XCTAssertGreaterThanOrEqual(generate.frame.height, 44)
        let close = app.buttons["Close"].firstMatch
        XCTAssertLessThan(generate.frame.maxY - close.frame.minY, 460)
        if tablet && app.frame.width >= 900 {
            // The action should occupy a small panel and leave the workspace visible.
            XCTAssertLessThan(generate.frame.width, app.frame.width * 0.55)
        }
        let boxed = app.buttons["Boxed"]
        XCTAssertTrue(boxed.waitForExistence(timeout: 5))
        boxed.tap()
        XCTAssertTrue(boxed.isSelected)
        capture("Auto captions style choices", in: app)
        app.buttons["Customize style"].tap()
        let apply = app.buttons["Apply"]
        XCTAssertTrue(apply.waitForExistence(timeout: 5))
        apply.tap()
        let custom = app.buttons["Edit custom style"]
        XCTAssertTrue(custom.waitForExistence(timeout: 5))
        XCTAssertTrue(custom.isSelected)
        XCTAssertFalse(boxed.isSelected)
        app.buttons["Close"].tap()
        XCTAssertTrue(app.buttons["Auto captions"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func capture(_ name: String, in app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
