import EditorCore
import UIKit
import XCTest
@testable import Editor

final class TimelineTrackButtonTests: XCTestCase {
    func testStripPreservesPlayheadGutterAndSeparatesBadgesFromAllStatuses() {
        for width in [320, 390, 459, 460, 568, 744, 1024, 1376] {
            let gutter = TrackStripLayout.gutter(width: CGFloat(width))
            XCTAssertEqual(gutter, width < 460 ? 88 : 94)
            XCTAssertGreaterThanOrEqual(gutter / 2, 44)
            for height: CGFloat in [68, 90] {
                let bounds = CGRect(x: 0, y: 0, width: gutter / 2, height: height)
                for count in 1...3 {
                    for badge in [true, false] {
                        let layout = TrackStripLayout(size: bounds.size, badge: badge, count: count)
                        XCTAssertTrue(bounds.contains(layout.badge))
                        for (i, icon) in layout.icons.enumerated() {
                            XCTAssertTrue(bounds.contains(icon))
                            XCTAssertFalse(icon.intersects(layout.badge))
                            if i > 0 { XCTAssertFalse(icon.intersects(layout.icons[i - 1])) }
                        }
                    }
                }
            }
        }
    }

    @MainActor
    func testLongNamesAndConcurrentStatesKeepIndependentTouchAndVoiceOverLabels() {
        var track = Track(kind: .video, name: "Upper camera wide shot", muted: true, hidden: true, locked: true)
        track.syncLocked = true
        let controls = TimelineTrackButton(track: track, role: .menu)
        let sync = TimelineTrackButton(track: track, role: .sync)
        XCTAssertEqual(controls.accessibilityLabel, "Upper camera wide shot track controls")
        XCTAssertEqual(controls.accessibilityValue, "Muted, Hidden, Locked")
        XCTAssertEqual(sync.accessibilityLabel, "Upper camera wide shot sync lock")
        XCTAssertEqual(sync.accessibilityValue, "On")
        XCTAssertEqual(controls.accessibilityIdentifier, "track.\(track.id)")
        XCTAssertEqual(sync.accessibilityIdentifier, "timeline.syncLock.\(track.id)")
        for button in [controls, sync] {
            button.frame = CGRect(x: 0, y: 0, width: 44, height: 68)
            button.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            button.layoutIfNeeded()
            XCTAssertTrue(button.isAccessibilityElement)
            XCTAssertEqual(button.layer.cornerRadius, 0)
            for point in [CGPoint(x: 1, y: 1), CGPoint(x: 22, y: 34), CGPoint(x: 43, y: 67)] {
                XCTAssertTrue(button.hitTest(point, with: nil) === button)
            }
        }
    }

    @MainActor
    func testWideRowKeepsFourIndependentControlsAndDescribesTheOutput() {
        for kind in [TrackKind.video, .audio] {
            let track = Track(kind: kind, name: "Dialogue", muted: true, hidden: kind == .video, locked: true)
            let buttons = [TimelineTrackButton.Role.menu, .sync, .output, .lock].map {
                TimelineTrackButton(track: track, role: $0)
            }
            let row = TimelineTrackRow(buttons)
            row.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            row.frame = CGRect(x: 0, y: 0, width: 176, height: 68)
            row.layoutIfNeeded()
            for (index, button) in buttons.enumerated() {
                XCTAssertTrue(button.isAccessibilityElement)
                XCTAssertEqual(button.frame.width, 44)
                XCTAssertTrue(row.hitTest(CGPoint(x: index * 44 + 1, y: 34), with: nil) === button)
                XCTAssertTrue(row.hitTest(CGPoint(x: index * 44 + 43, y: 34), with: nil) === button)
            }
            XCTAssertEqual(buttons[2].accessibilityValue, kind == .video ? "Hidden" : "Muted")
            XCTAssertEqual(buttons[3].accessibilityValue, "Locked")
        }
    }
}
