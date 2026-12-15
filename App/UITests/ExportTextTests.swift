import XCTest

final class ExportTextTests: XCTestCase {
    @MainActor
    private func demo() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
        app.launchArguments = ["-demo"]
        app.launch()
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["editor.play"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        return app
    }

    @MainActor
    private func open(_ name: String, in app: XCUIApplication) {
        app.buttons["Export video"].tap()
        XCTAssertTrue(app.buttons["Start export"].waitForExistence(timeout: 5))
        let link = app.buttons[name]
        if !link.exists || !link.isHittable { app.swipeUp() }
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
    }

    @MainActor
    func testSubtitleFormatsAndCopy() {
        let app = demo()
        app.buttons["Add title"].tap()
        let title = app.textViews["title.text"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        title.tap()
        title.typeText("After Hours")
        app.buttons["Done"].firstMatch.tap()
        open("Subtitles", in: app)
        let format = app.descendants(matching: .any)["subtitle.format"].firstMatch
        XCTAssertTrue(format.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Share or save .srt"].exists)
        let speakers = app.switches["subtitle.speakers"].firstMatch
        XCTAssertFalse(speakers.exists)
        format.tap()
        app.buttons["WebVTT"].tap()
        XCTAssertTrue(speakers.waitForExistence(timeout: 3))
        XCTAssertFalse(speakers.isEnabled) // A typed title has no assigned speaker.
        app.switches["Keep styling"].tap()
        XCTAssertTrue(app.buttons["Share or save .vtt"].exists)
        let preview = app.staticTexts["subtitle.preview"]
        XCTAssertTrue(preview.label.contains("WEBVTT"))
        XCTAssertTrue(preview.label.contains("After Hours"))
        capture("Styled WebVTT subtitle preview", app)
        format.tap()
        app.buttons["Plain text transcript"].tap()
        XCTAssertFalse(app.switches["Keep styling"].exists)
        XCTAssertFalse(speakers.exists)
        XCTAssertTrue(app.buttons["Share or save .txt"].exists)
        app.buttons["Copy subtitles"].tap()
        XCTAssertTrue(app.buttons["Copied"].waitForExistence(timeout: 1))
    }

    @MainActor
    func testChapterLinesAndWarnings() {
        let app = demo()
        app.buttons["Add marker"].tap()
        open("YouTube chapters", in: app)
        let copy = app.buttons["Copy chapters"]
        XCTAssertTrue(copy.waitForExistence(timeout: 5))
        let warning = NSPredicate(format: "label CONTAINS 'at least 3 chapters'")
        XCTAssertTrue(app.descendants(matching: .any).matching(warning).firstMatch.exists)
        capture("YouTube chapter lines and warnings", app)
        copy.tap()
        XCTAssertTrue(app.buttons["Copied"].waitForExistence(timeout: 1))
    }

    @MainActor
    private func capture(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
