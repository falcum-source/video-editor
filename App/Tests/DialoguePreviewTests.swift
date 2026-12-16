import EditorCore
import XCTest
#if canImport(UIKit)
import CoreGraphics
#endif
@testable import Editor

final class DialoguePreviewTests: XCTestCase {
    func testCompactWidthsFitGameDialogueAndReachTheNextPreset() {
        for width in 280...744 {
            let size = CGSize(width: width, height: 326)
            for large in [false, true] {
                let layout = CaptionPickerLayout(area: size, largeText: large, actionLine: large ? 48 : 20)
                let remaining = size.width - 24 - layout.tileWidth * 2 - 8
                XCTAssertGreaterThanOrEqual(remaining, large ? 0 : 52)
                XCTAssertGreaterThanOrEqual(layout.tileWidth, 98)
            }
        }
    }

    func testLandscapeKeyboardAndLargeTypeCanScrollPastGenerationAction() {
        for height in 44...420 {
            let area = CGSize(width: 320, height: height)
            for line in [CGFloat(20), 26, 38, 55] {
                let large = line >= 30
                let layout = CaptionPickerLayout(area: area, largeText: large, actionLine: line)
                let action = max(46, line * (large ? 4 : 2)) + 12
                if layout.pinAction {
                    XCTAssertGreaterThanOrEqual(area.height - action, 104)
                } else {
                    XCTAssertLessThan(area.height - action, 104)
                }
            }
        }
    }

    func testSampleUsesTwoRealPopsAndOneStaticFrameWithReducedMotion() {
        let look = GameDialogue.title(for: 1)
        let moving = DialoguePreview(look: look, animated: true)
        XCTAssertFalse(GameDialogue.glows(moving.title))
        XCTAssertEqual(moving.times.count, 8)
        XCTAssertEqual(moving.fade, GameDialogue.fade)
        let frames = moving.times.map { GameDialogue.frame(moving.title, at: $0, clipDuration: DialoguePreview.duration) }
        XCTAssertEqual(frames.first?.words.first?.scale, 1.05)
        XCTAssertEqual(frames.first?.words.last?.opacity, 0)
        XCTAssertEqual(frames[4].words.last?.scale, 1.05)
        XCTAssertEqual(frames.last?.words.last?.scale, 1)
        let still = DialoguePreview(look: look, animated: false)
        XCTAssertEqual(still.times.count, 1)
        XCTAssertEqual(GameDialogue.frame(still.title, at: still.times[0], clipDuration: DialoguePreview.duration),
                       frames.last)
    }

    #if canImport(UIKit)
    func testPreviewRendererCreatesCompactTransparentFrames() async throws {
        let sample = DialoguePreview(look: GameDialogue.title(for: 0), animated: true)
        let images = await DialoguePreviewRenderer.shared.frames(for: sample)
        XCTAssertEqual(images.count, sample.times.count)
        for image in images {
            XCTAssertEqual(image.width, 248)
            XCTAssertEqual(image.height, 108)
            XCTAssertNotEqual(image.alphaInfo, .none)
            XCTAssertLessThan(image.bytesPerRow * image.height, 256 * 1024)
        }
    }
    #endif
}
