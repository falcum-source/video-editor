import XCTest
@testable import Editor

final class TranscriptPanelLayoutTests: XCTestCase {
    func testSearchControlsLeaveSpaceForTypingAtCompactWidths() {
        for width in 216...820 {
            let size = CGSize(width: width, height: 330)
            let layout = TranscriptPanelLayout(viewport: size, largeText: false)
            if !layout.stackSearch {
                XCTAssertGreaterThanOrEqual(size.width - 3 * 44 - 62 - 8, 132)
            }
            XCTAssertTrue(TranscriptPanelLayout(viewport: size, largeText: true).stackSearch)
        }
        XCTAssertFalse(TranscriptPanelLayout(viewport: CGSize(width: 369, height: 400), largeText: false).stackSearch)
    }

    func testWordSelectionSurvivesShortAndKeyboardSizedWindows() {
        for height in 64...840 {
            let layout = TranscriptPanelLayout(viewport: CGSize(width: 296, height: height), largeText: true)
            XCTAssertGreaterThanOrEqual(layout.minimumReaderHeight, 96)
            XCTAssertLessThanOrEqual(layout.minimumReaderHeight, 184)
            if height >= 144 {
                XCTAssertGreaterThanOrEqual(CGFloat(height) - layout.minimumReaderHeight, 44)
            }
        }
    }
}
