import XCTest
@testable import Editor

final class MediaPanelLayoutTests: XCTestCase {
    func testShortStudioPaneShowsSourcesAndFirstResult() {
        for width in stride(from: 208, through: 330, by: 1) {
            for height in stride(from: 100, through: 215, by: 1) {
                let panel = MediaPanelLayout(size: CGSize(width: width, height: height))
                XCTAssertEqual(panel.contentHeight, CGFloat(height))
                XCTAssertTrue(panel.compactTiles)
                let available = CGFloat(width) - (panel.rail ? 53 : 0)
                XCTAssertGreaterThanOrEqual(available, 3 * 44 + 8)
                // Album, Cancel and Add stay available above the gallery.
                let rows = panel.contentHeight - (panel.rail ? 0 : 45) - 45
                XCTAssertGreaterThanOrEqual(rows, 10 + 44)
                XCTAssertGreaterThanOrEqual(available - 12, 2 * panel.galleryMinimum + 4)
                XCTAssertGreaterThanOrEqual(panel.galleryMinimum * 0.75, 44)
            }
        }
    }

    func testStudioWideKeepsCompactMediaRowsAndTwoDraggableGalleryTiles() {
        for width in 141...208 {
            for height in 100...159 {
                let panel = MediaPanelLayout(size: CGSize(width: width, height: height))
                let remaining = panel.contentHeight - (panel.rail ? 0 : 45) - 45
                let rowWidth = CGFloat(width) - (panel.rail ? 53 : 0)
                XCTAssertGreaterThanOrEqual(remaining, 46)
                XCTAssertGreaterThanOrEqual(rowWidth - 10, 128)
                XCTAssertGreaterThanOrEqual(rowWidth - 12, 2 * panel.galleryMinimum + 4)
                XCTAssertGreaterThanOrEqual(panel.galleryMinimum * 0.75, 44)
                XCTAssertGreaterThanOrEqual(rowWidth - 8, 3 * 44)
                XCTAssertLessThanOrEqual(panel.contentHeight - panel.size.height, 36)
                if height >= 136 { XCTAssertEqual(panel.contentHeight, panel.size.height) }
            }
        }
    }

    func testThinFloatingPaneAndTallBrowserKeepTabsAboveGrid() {
        let thin = MediaPanelLayout(size: CGSize(width: 142, height: 96))
        XCTAssertFalse(thin.rail)
        XCTAssertGreaterThanOrEqual(thin.contentHeight, 45 + 45 + 46)
        let tall = MediaPanelLayout(size: CGSize(width: 330, height: 285))
        XCTAssertFalse(tall.rail)
        XCTAssertFalse(tall.compactTiles)
        XCTAssertEqual(tall.galleryMinimum, 96)
    }
}
