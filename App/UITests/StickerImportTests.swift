import XCTest

final class StickerImportTests: XCTestCase {
    @MainActor
    func testStickerFileChoice() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo"]
        app.launch()
        let media = app.buttons["Add media"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: media)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
        media.tap()
        XCTAssertTrue(app.buttons["Stickers from Files"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Photos"].exists)
        XCTAssertTrue(app.buttons["Files"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Sticker import alongside Photos and Files"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
