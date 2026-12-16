import Foundation
import XCTest
@testable import Editor

final class KeyframeSheetLayoutTests: XCTestCase {
    func testShortLandscapeSharesHeaderAndRetainsAFullPlot() {
        // Usable sheet after safe areas and padding.
        let area = CGSize(width: 544, height: 240)
        let layout = KeyframeSheetLayout(size: area, lineHeight: 18, largeText: false)
        XCTAssertTrue(layout.combined)
        XCTAssertFalse(layout.scrolls)
        XCTAssertEqual(layout.plotHeight, 118)
        XCTAssertEqual(layout.readoutHeight, 22)
        XCTAssertEqual(layout.modeWidth, 56)
        XCTAssertGreaterThanOrEqual(layout.titleWidth, 96)
        let portrait = KeyframeSheetLayout(size: CGSize(width: 296, height: 300), lineHeight: 18, largeText: false)
        XCTAssertFalse(portrait.combined)
        XCTAssertFalse(portrait.scrolls)
        XCTAssertEqual(portrait.plotHeight, 130)
    }

    func testSheetTargetsAndReadoutSurviveNarrowingAndLargeText() {
        for width: CGFloat in [190, 220, 243, 244, 296, 366, 459, 460, 503, 504, 544, 720] {
            for height in stride(from: CGFloat(180), through: 440, by: 2) {
                for line: CGFloat in [18, 24, 32, 43.2] {
                    let layout = KeyframeSheetLayout(size: CGSize(width: width, height: height),
                                                     lineHeight: line, largeText: line >= 32)
                    XCTAssertGreaterThanOrEqual(layout.titleWidth, 50)
                    XCTAssertGreaterThanOrEqual(layout.modeWidth, 44)
                    XCTAssertGreaterThanOrEqual(layout.toolWidth, 5 * 44)
                    XCTAssertGreaterThanOrEqual(layout.plotHeight, 100)
                    XCTAssertGreaterThanOrEqual(layout.readoutHeight, line)
                    let rows: CGFloat = layout.combined ? 2 : 3
                    let used = rows * 44 + (rows + 1) * 4 + layout.readoutHeight + layout.plotHeight
                    XCTAssertEqual(layout.scrolls, used > height)
                    if !layout.scrolls { XCTAssertEqual(used, height) }
                    if height >= 292 { XCTAssertFalse(layout.scrolls) }
                }
            }
        }
    }
}
