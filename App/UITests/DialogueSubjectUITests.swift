import UIKit
import XCTest

final class DialogueSubjectUITests: XCTestCase {
    @MainActor
    func testChooseSpeakerOnPlayheadFrameResetAndDeclineReplacement() {
        continueAfterFailure = false
        let original = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        defer { XCUIDevice.shared.orientation = original }
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-demoGameDialogue", "-demoDialogueSubjects"]
        app.launch()
        let captions = app.buttons["Auto captions"]
        XCTAssertTrue(captions.waitForHittable(timeout: 45))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '00:00:00:44'"),
                                              object: app.staticTexts["editor.timecode"].firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        captions.tap()
        let speakers = app.buttons["caption.speakers"]
        revealCaptionRow(speakers, in: app)
        speakers.tap()
        let choose = app.buttons["caption.speakers.follow.0"]
        revealCaptionRow(choose, in: app)
        assertMinimumTouchTarget(choose)
        XCTAssertTrue(choose.label.contains("Nova"))
        choose.tap()
        let picture = app.descendants(matching: .any).matching(identifier: "caption.follow.picture").firstMatch
        XCTAssertTrue(picture.waitForHittable(timeout: 15))
        let track = app.buttons["caption.follow.track"]
        XCTAssertTrue(track.appears(within: 5))
        XCTAssertFalse(track.isEnabled)
        XCTAssertTrue(app.staticTexts["caption.follow.warning"].exists)
        let visor = picture.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.5))
        visor.tap()
        XCTAssertTrue(track.waitForHittable())
        XCTAssertTrue((picture.value as? String)?.contains("25%") == true)
        let width = app.sliders["Box width"]
        XCTAssertTrue(width.waitForHittable())
        width.adjust(toNormalizedSliderPosition: 0.22)
        let reset = app.buttons["caption.follow.reset"]
        XCTAssertTrue(reset.waitForHittable())
        reset.tap()
        XCTAssertFalse(track.isEnabled)
        let start = picture.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.39))
        let end = picture.coordinate(withNormalizedOffset: CGVector(dx: 0.32, dy: 0.61))
        start.press(forDuration: 0.08, thenDragTo: end)
        XCTAssertTrue(track.waitForHittable())
        let shot = XCTAttachment(screenshot: app.editorScreenshot())
        shot.name = "Follow Nova · manual subject selection"
        shot.lifetime = .keepAlways
        add(shot)
        track.tap()
        let alert = app.alerts["Replace position keyframes?"]
        XCTAssertTrue(alert.buttons["Replace and track"].waitForHittable())
        alert.buttons["Cancel"].tap()
        let cancel = app.buttons["caption.follow.cancel"]
        XCTAssertTrue(cancel.waitForHittable())
        cancel.tap()
        XCTAssertTrue(choose.waitForHittable())
    }
}
