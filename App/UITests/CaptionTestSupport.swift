import UIKit
import XCTest

extension XCTestCase {
    /// The track menu stays in the vertical form even when no speakers exist.
    /// The nested strip of presets is a separate, horizontal scroll view.
    @MainActor
    func revealCaptionRow(_ row: XCUIElement, in app: XCUIApplication, action: String = "Generate captions",
                          file: StaticString = #filePath, line: UInt = #line) {
        let form = app.scrollViews.containing(.button, identifier: "captions.track").firstMatch
        let submit = app.buttons[action]
        guard row.appears(within: 5), submit.appears(within: 5) else {
            return XCTFail("Missing caption control or \(action). \(row.debugDescription)", file: file, line: line)
        }
        revealCaptionControl(row, in: form, footer: submit, file: file, line: line)
    }

    @MainActor
    func revealSpeakerSwatch(_ swatch: XCUIElement, in app: XCUIApplication,
                             file: StaticString = #filePath, line: UInt = #line) {
        let sheet = app.scrollViews.containing(.textField, identifier: "caption.speakers.name").firstMatch
        revealCaptionControl(swatch, in: sheet, footer: nil, file: file, line: line)
    }

    @MainActor
    private func revealCaptionControl(_ control: XCUIElement, in scroll: XCUIElement, footer: XCUIElement?,
                                      file: StaticString, line: UInt) {
        guard scroll.appears(within: 5) else {
            return XCTFail("Missing caption scroll view", file: file, line: line)
        }
        let frame = scroll.frame
        let bottom = min(frame.maxY, footer.map { $0.frame.minY - 4 } ?? frame.maxY)
        let height = bottom - frame.minY
        guard height > 44 else {
            return XCTFail("No room to reveal a caption control in \(frame)", file: file, line: line)
        }
        // Lazy colour cells can be absent until scrolled into view. Keep the
        // drag in the leading gutter, away from the preset strip and switches.
        for pass in 0...3 {
            let target = control.exists ? control.frame : nil
            var delta = height * 0.5
            if let target, !target.isEmpty {
                let lower = target.maxY - bottom
                let upper = frame.minY - target.minY
                if max(lower, upper) <= 1 {
                    XCTAssertTrue(control.waitForHittable(), "Caption control is covered: \(target)", file: file, line: line)
                    return
                }
                delta = lower > upper ? lower + 10 : -upper - 10
            }
            guard pass < 3 else { break }
            let start = scroll.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: 7, dy: height * (delta > 0 ? 0.8 : 0.2)))
            let distance = min(height * 0.6, max(24, abs(delta)))
            let end = start.withOffset(CGVector(dx: 0, dy: delta > 0 ? -distance : distance))
            start.press(forDuration: 0.08, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.15)
        }
        XCTFail("Caption control outside \(frame.minY)...\(bottom). \(control.debugDescription)", file: file, line: line)
    }

    @MainActor
    func revealNextCaptionPreset(_ preset: XCUIElement, in app: XCUIApplication,
                                 file: StaticString = #filePath, line: UInt = #line) {
        let track = app.buttons["captions.track"]
        guard track.appears(within: 5), preset.appears(within: 5) else {
            return XCTFail("Missing preset or track menu", file: file, line: line)
        }
        // The full-width track menu and preset strip have the same insets.
        let strip = track.frame
        let tile = preset.frame
        if tile.maxX > strip.maxX {
            let start = track.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0))
                .withOffset(CGVector(dx: 0, dy: tile.midY - strip.minY))
            let distance = min(strip.width * 0.7, tile.maxX - strip.maxX + 24)
            start.press(forDuration: 0.08, thenDragTo: start.withOffset(CGVector(dx: -distance, dy: 0)),
                        withVelocity: .slow, thenHoldForDuration: 0.15)
        }
        XCTAssertTrue(preset.waitForHittable(), file: file, line: line)
        XCTAssertTrue((strip.minX...strip.maxX).contains(preset.frame.midX),
                      "The preset centre is outside the strip", file: file, line: line)
    }
}
