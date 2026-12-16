import UIKit
import XCTest

final class ProjectImportTests: XCTestCase {
    @MainActor
    func testReviewAndSaveEDLInDemoStore() {
        let previousOrientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = previousOrientation }
        let app = XCUIApplication()
        continueAfterFailure = false
        let edl = """
        TITLE: Road test
        001  CAM1  V  C  00:00:00:00 00:00:03:00 01:00:00:00 01:00:03:00
        * SOURCE FILE: /Footage/drive.mov
        """
        // Pass the multiline file as one launch argument, including its original line breaks.
        app.launchArguments = ["-demo", "-demoImportEDL", Data(edl.utf8).base64EncodedString()]
        app.launch()
        let playable = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                                 object: app.buttons["editor.play"])
        guard XCTWaiter.wait(for: [playable], timeout: 30) == .completed else {
            XCTFail("No playable demo project")
            return
        }
        app.buttons["Layout"].tap()
        app.buttons["Projects"].tap()
        let start = app.buttons["Import Project"]
        XCTAssertTrue(start.waitForHittable())
        start.tap()
        let sample = app.buttons["Preview sample EDL"]
        XCTAssertTrue(sample.waitForHittable())
        capture(app, "Import project")
        sample.tap()
        let save = app.buttons["Save as new project"]
        let rate = app.descendants(matching: .any)["import.frameRate"].firstMatch
        XCTAssertTrue(rate.waitForExistence(timeout: 5))
        // Form only creates visible rows. Reveal the notes before reading their full labels.
        let note = app.descendants(matching: .any)["import.note.0"].firstMatch
        if !note.exists { app.swipeUp() }
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        XCTAssertTrue(note.label.contains("24 frames per second was assumed"), note.label)
        capture(app, "Review EDL")
        if !rate.isHittable { app.swipeDown() }
        XCTAssertTrue(rate.waitForHittable())
        rate.tap()
        let choice = app.buttons["25 fps"].firstMatch
        XCTAssertTrue(choice.waitForHittable())
        choice.tap()
        // Do not count the temporary removal of all notes during a re-read as success.
        let updated = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND label CONTAINS 'only cuts and transitions'"),
            object: note)
        XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 5), .completed)
        XCTAssertFalse(app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'was assumed'")).firstMatch.exists)
        if !save.isHittable { app.swipeUp() }
        XCTAssertTrue(save.waitForHittable())
        save.tap()
        XCTAssertTrue(app.buttons["Locate drive.mov"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Find all in folder"].exists)
        XCTAssertTrue(app.staticTexts["/Footage/drive.mov"].exists)
        capture(app, "Relink media")
        app.buttons["Projects"].tap()
        let options = app.buttons["Options for Road test"]
        XCTAssertTrue(options.waitForExistence(timeout: 5))
        options.tap()
        app.buttons["Relink media"].tap()
        XCTAssertTrue(app.buttons["Locate drive.mov"].waitForExistence(timeout: 5))
        capture(app, "Resume relinking from library")
        app.buttons["Open project"].tap()
        XCTAssertTrue(app.buttons["Layout"].waitForExistence(timeout: 5))
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
