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

    func testThinFloatingPaneAndTallBrowserKeepTabsAboveGrid() {
        let thin = MediaPanelLayout(size: CGSize(width: 142, height: 96))
        XCTAssertFalse(thin.rail)
        XCTAssertGreaterThanOrEqual(thin.contentHeight, 45 + 45 + 10 + 44)
        let tall = MediaPanelLayout(size: CGSize(width: 330, height: 285))
        XCTAssertFalse(tall.rail)
        XCTAssertFalse(tall.compactTiles)
        XCTAssertEqual(tall.galleryMinimum, 96)
    }
}
