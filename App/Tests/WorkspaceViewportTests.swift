import XCTest
@testable import Editor

final class WorkspaceViewportTests: XCTestCase {
    func testOrderActionFollowsTheActualLayout() {
        for (width, height, phone, expected) in [
            (320, 568, true, WorkspaceViewport.rows), (564, 320, true, .rows),
            (565, 320, true, .phoneColumns), (812, 354, true, .phoneColumns),
            (719, 500, false, .rows), (720, 740, false, .rows),
            (720, 500, false, .desktop), (1280, 960, false, .desktop)
        ] {
            let size = CGSize(width: width, height: height)
            let viewport = WorkspaceViewport(size: size, phone: phone, pad: !phone)
            XCTAssertEqual(viewport, expected, "\(size)")
            XCTAssertEqual(viewport.orderTitle, expected == .phoneColumns ? "Timeline on left" : "Timeline on top")
        }
    }

    func testShortPhoneUsesFullScrollableSequenceWhenKeyboardReducesHeight() {
        for first in [true, false] {
            for height in 0...360 {
                let layout = PanelLayout(size: CGSize(width: 700, height: height),
                                         rowFraction: 0.5, sideFraction: 0.25, timelineFirst: first)
                XCTAssertEqual(WorkspaceViewport.phoneColumns.scrollsSequence(in: layout),
                               CGFloat(height) < PanelLayout.contentHeight(.sequence))
            }
        }
    }

    func testReturningFromCompactEffectsRestoresSequenceInSavedReviewDock() throws {
        var panels = try XCTUnwrap(WorkspacePreset.review.layout.panels)
        panels.reveal(.effects)
        XCTAssertFalse(panels.isVisible(.sequence))
        let restored = panels.revealingCompactTimeline
        XCTAssertEqual(restored.groups, panels.groups)
        XCTAssertEqual(restored.windows, panels.windows)
        let data = try JSONEncoder().encode(restored)
        XCTAssertEqual(SavedPanelReader().read(data).custom?.active(.bottom), .sequence)
    }

    func testCompactTimelineLeavesVisibleToolsAndWindowOrderUntouched() throws {
        var panels = try XCTUnwrap(WorkspacePreset.wide.layout.panels)
        panels.reveal(.mixer)
        panels.reveal(.transcript)
        XCTAssertTrue(panels.isVisible(.mixer))
        XCTAssertTrue(panels.isVisible(.transcript))
        let data = try JSONEncoder().encode(panels)
        let saved = try XCTUnwrap(SavedPanelReader().read(data).custom)
        XCTAssertEqual(saved.revealingCompactTimeline, panels)
        panels.float(.sequence)
        panels.float(.controls)
        XCTAssertEqual(panels.revealingCompactTimeline, panels)
    }
}
