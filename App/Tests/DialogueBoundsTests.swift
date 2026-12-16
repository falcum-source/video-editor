import EditorCore
import Foundation
import XCTest
@testable import Editor

final class DialogueBoundsTests: XCTestCase {
    func testSharedSoftShadowFitsTheRasterDuringWordSnap() {
        let title = CaptionStyle.gameDialogue.style.title
        let height: CGFloat = 110
        let margin = CGFloat(title.outlineWidth + 3 * title.shadowRadius +
            max(abs(title.shadowOffsetX), abs(title.shadowOffsetY)))
        let word = CGRect(x: 0, y: 0, width: 166, height: 110)
        let ink = word.insetBy(dx: 2, dy: -12)
        let raster = DialogueBounds.raster(ink: [ink], words: [word],
            states: [TitleWordState(scale: 1.05, blur: 1)], height: height, legacy: false, padding: margin)
        XCTAssertTrue(raster.contains(ink.insetBy(dx: -height * margin, dy: -height * margin)))
    }

    func testEveryExposureIncludesAccentOverhangAndGlow() {
        for width: CGFloat in [390, 2160, 3840] {
            let height = width * 0.031
            let word = CGRect(x: width * 0.09, y: 250, width: width * 0.82, height: height * 1.4)
            let ink = CGRect(x: word.minX - height * 0.15, y: word.minY - height * 0.4,
                             width: word.width + height * 0.18, height: height * 1.55)
            for pop in [1.0, 1.01, 1.05] {
                let layer = DialogueBounds.layer(ink: ink, word: word, height: height, scale: pop)
                let raster = DialogueBounds.raster(ink: [ink], words: [word],
                                                   states: [TitleWordState(scale: pop)], height: height)
                let spread = DialogueBounds.spread(pop)
                for sample in [1 - spread, 1, 1 + spread] {
                    let expansion = (0.07 + 3 * 0.18) * height + 1
                    let exposure = ink.insetBy(dx: -expansion, dy: -expansion)
                    for x in [exposure.minX, exposure.maxX] {
                        for y in [exposure.minY, exposure.maxY] {
                            let dx = (x - word.midX) * sample, dy = (y - word.midY) * sample
                            XCTAssertTrue(layer.contains(CGPoint(x: word.midX + dx, y: word.midY + dy)))
                            XCTAssertTrue(raster.contains(CGPoint(x: word.midX + dx * pop, y: word.midY + dy * pop)))
                        }
                    }
                }
            }
        }
        XCTAssertEqual(DialogueBounds.maximumScale, 1.05 * (1 + DialogueBounds.spread(1.05)), accuracy: 0.0001)
    }

    func testHiddenWordsDoNotRequireBackingPixels() {
        let ink = [300, 1400, 2500].map { CGRect(x: $0, y: 1010, width: 1000, height: 120) }
        let hidden = TitleWordState(opacity: 0)
        let empty = DialogueBounds.raster(ink: ink, words: ink, states: [hidden, hidden, hidden], height: 120)
        XCTAssertTrue(empty.isNull)
        let first = DialogueBounds.raster(ink: ink, words: ink, states: [TitleWordState(), hidden, hidden], height: 120)
        let all = DialogueBounds.raster(ink: ink, words: ink, states: [], height: 120)
        XCTAssertTrue(first.contains(ink[0]))
        XCTAssertFalse(first.intersects(ink[1]))
        XCTAssertTrue(all.contains(ink[2]))
        XCTAssertLessThan(first.width * first.height, 0.35 * all.width * all.height)
    }

    func testSharedShutterUsesBlurIndependentOfWordEmphasisOrLength() {
        for width: CGFloat in [110, 500, 3_200] {
            let word = CGRect(x: 120, y: 100, width: width, height: 100)
            let height: CGFloat = 80
            XCTAssertEqual(DialogueBounds.shutter(blur: 0, extent: word, height: height), 0)
            for amount in [0.25, 0.5, 1.0] {
                let d = DialogueBounds.shutter(blur: amount, extent: word, height: height)
                XCTAssertEqual(d * width, CGFloat(amount) * 0.04 * height, accuracy: 0.001)
                for scale in [1.0, 1.05, 1.25] {
                    let ink = word.insetBy(dx: -4, dy: -18)
                    let raster = DialogueBounds.raster(ink: [ink], words: [word],
                        states: [TitleWordState(scale: scale, blur: amount)], height: height, legacy: false)
                    let spread = CGFloat(scale) * (1 + d)
                    let x = word.midX + (ink.maxX + height * 0.61 - word.midX) * spread
                    let y = word.midY + (ink.minY - height * 0.61 - word.midY) * spread
                    XCTAssertTrue(raster.contains(CGPoint(x: x, y: y)))
                }
            }
        }
    }
}
