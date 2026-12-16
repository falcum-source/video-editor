import UIKit
import XCTest

final class SubjectStillUITests: XCTestCase {
    @MainActor
    func testPickReviewAndSaveOneCutout() throws {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.orientation
        let tablet = UIDevice.current.userInterfaceIdiom == .pad
        device.orientation = tablet ? .landscapeLeft : .portrait
        defer { device.orientation = original }
        let app = XCUIApplication()
        app.launchArguments = ["-demo", "-demoCutoutStill"]
        app.launch()
        XCTAssertTrue(app.buttons["editor.play"].waitForHittable(timeout: 30))
        if tablet { restoreEditorLayout(app) }
        let clip = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'editor.clip.' AND label BEGINSWITH 'Shapes,'"
        )).firstMatch
        XCTAssertTrue(clip.waitForHittable())
        if !clip.isSelected { clip.tap() }
        let controls = app.buttons["Effect Controls"]
        XCTAssertTrue(controls.waitForHittable())
        if !controls.isSelected { controls.tap() }
        let masks = app.buttons["Masks settings"]
        scrollInspectorTo(masks, in: app)
        if !masks.isSelected { masks.tap() }
        let open = app.buttons["roto.still"]
        scrollInspectorTo(open, in: app)
        assertMinimumTouchTarget(open)
        open.tap()

        let source = app.descendants(matching: .any)["roto.still.source"].firstMatch
        let review = app.descendants(matching: .any)["roto.still.review"].firstMatch
        let choose = app.buttons["roto.still.choose"]
        let save = app.buttons["roto.still.add"]
        let again = app.buttons["roto.still.again"]
        XCTAssertTrue(choose.waitForHittable(timeout: 15))
        XCTAssertTrue(source.appears(within: 5))
        XCTAssertFalse(save.exists)
        capture("Cutout still – choose a subject", app)
        // Tap the lower right diamond. A flipped or letterboxed map misses it.
        source.coordinate(withNormalizedOffset: CGVector(dx: 0.74, dy: 0.70)).tap()
        XCTAssertTrue(save.waitForHittable())
        XCTAssertTrue(review.appears(within: 5))
        assertMinimumTouchTarget(save)
        try check(review, diamond: true)
        capture("Cutout still – transparent diamond", app)

        XCTAssertTrue(again.waitForHittable())
        again.tap()
        XCTAssertTrue(choose.waitForHittable())
        choose.tap()
        let first = app.buttons["Subject 1 · Top left"].firstMatch
        XCTAssertTrue(first.waitForHittable())
        first.tap()
        XCTAssertTrue(save.waitForHittable())
        XCTAssertTrue(review.appears(within: 5))
        try check(review, diamond: false)
        capture("Cutout still – reselect by menu", app)
        save.tap()
        XCTAssertTrue(app.staticTexts["Added to Project Media."].appears(within: 10))
        let done = app.buttons["roto.still.close"]
        XCTAssertTrue(done.waitForHittable())
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5))
        undoInspectorEdit(app, expecting: "Add cutout")
    }

    /// Verify the visible alpha preview, not just a change of controls.
    @MainActor
    private func check(_ review: XCUIElement, diamond: Bool) throws {
        let image = try XCTUnwrap(review.screenshot().image.cgImage)
        func sample(_ x: Double, _ y: Double) throws -> [UInt8] {
            let rect = CGRect(x: Double(image.width) * x, y: Double(image.height) * y, width: 4, height: 4).integral
            let patch = try XCTUnwrap(image.cropping(to: rect))
            var pixel = [UInt8](repeating: 0, count: 4)
            try pixel.withUnsafeMutableBytes { raw in
                let context = try XCTUnwrap(CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                                       bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(patch, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            return pixel
        }
        let left = try sample(0.26, 0.29), right = try sample(0.74, 0.70)
        XCTAssertGreaterThan(diamond ? right[2] : left[0], 160)
        XCTAssertLessThan((diamond ? left : right).prefix(3).max() ?? 255, 130)
    }

    @MainActor
    private func capture(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.editorScreenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
