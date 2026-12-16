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
                let actual = layout.sequenceFrame(sideBySide: true).height
                XCTAssertEqual(SequenceViewport(height: actual) != .full,
                               CGFloat(height) < PanelLayout.contentHeight(.sequence))
            }
        }
    }

    func testSearchKeepsTheActiveFieldInRowsAcrossKeyboardVisibilityUntilWidthChanges() {
        let active: CGFloat = 744
        for height: CGFloat in [1024, 740, 490, 360] {
            let size = CGSize(width: active, height: height)
            XCTAssertEqual(WorkspaceViewport(size: size, phone: false, pad: true,
                                              compactSearchWidth: active), .rows)
        }
        let wider = CGSize(width: 1024, height: 490)
        XCTAssertEqual(WorkspaceViewport(size: wider, phone: false, pad: true,
                                          compactSearchWidth: active), .desktop)
    }

    func testShortStudioWindowsKeepTheMenuAboveExportAtEveryScrollPosition() throws {
        for preset in [WorkspacePreset.studio, .wide] {
            let workspace = preset.layout
            let panels = try XCTUnwrap(workspace.panels)
            let dock = try XCTUnwrap(panels.dock(of: .sequence))
            XCTAssertTrue(panels.usesOriginalHeader(.sequence))
            for (w, h) in [(720, 360), (768, 384), (744, 340), (1024, 420)] {
                for first in [true, false] {
                    let layout = PanelLayout(size: CGSize(width: w, height: h - 44),
                                             rowFraction: CGFloat(workspace.monitorPercent) / 100,
                                             sideFraction: CGFloat(workspace.browserPercent) / 168,
                                             timelineFirst: first)
                    let height = try XCTUnwrap(layout.frames(panels)[dock]).height
                    XCTAssertEqual(SequenceViewport(height: height), .scrollBody)
                    XCTAssertGreaterThanOrEqual(height - SequenceViewport.header, 56)
                    XCTAssertLessThan(height, PanelLayout.contentHeight(.sequence))
                }
            }
        }
    }

    func testSplitViewAvoidsNestedInspectorScrollingAndFloatsKeepRealTimelineHeight() {
        let split = PanelLayout(size: CGSize(width: 640, height: 320 - 44),
                                rowFraction: 0.5, sideFraction: 0.25, timelineFirst: false)
        let height = split.sequenceFrame(sideBySide: false).height
        XCTAssertEqual(SequenceViewport(height: height, inspector: true), .full)
        XCTAssertEqual(SequenceViewport(height: height), .scrollBody)
        XCTAssertEqual(SequenceViewport(height: 300 - 88), .scrollBody)
        XCTAssertEqual(SequenceViewport(height: 320 - 88), .full)
        XCTAssertEqual(SequenceViewport(height: 88, inspector: true), .full)
        XCTAssertEqual(SequenceViewport(height: 87, inspector: true), .scrollAll)
        XCTAssertEqual(SequenceViewport(height: 99), .scrollAll)
        XCTAssertEqual(SequenceViewport(height: 100), .scrollBody)
        XCTAssertEqual(SequenceViewport(height: 132, joined: true), .scrollAll)
        XCTAssertEqual(SequenceViewport(height: 232, joined: true), .full)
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
