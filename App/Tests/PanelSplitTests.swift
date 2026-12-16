import XCTest
@testable import Editor

final class PanelSplitTests: XCTestCase {
    func testShortStandardWorkspaceKeepsTimelineAndDropGuidesAligned() throws {
        for first in [false, true] {
            for height: CGFloat in [276, 355, 356, 370, 371, 372, 460, 720] {
                let size = CGSize(width: 720, height: height)
                for percent in [40, 50, 60] {
                    let ratio = CGFloat(percent) / 100
                    let canvas = PanelLayout(size: size, rowFraction: ratio, sideFraction: 0.25, timelineFirst: first)
                    let program = PanelSplit.programHeight(size, fraction: ratio)
                    let sequence = canvas.sequenceFrame(sideBySide: false)
                    XCTAssertGreaterThanOrEqual(program, 136)
                    XCTAssertEqual(program + sequence.height + 3, height, accuracy: 0.001)
                    if height >= 355 { XCTAssertGreaterThanOrEqual(sequence.height, 216) }
                    if height >= 371 { XCTAssertGreaterThanOrEqual(sequence.height, 232) }
                    let frames = canvas.frames(PanelArrangement(), standardWidth: 208)
                    XCTAssertEqual(frames[.bottom], sequence)
                    let split = PanelSplit(direction: .rows, layout: canvas, panels: nil)
                    let grip = try XCTUnwrap(split.grip(percent))
                    XCTAssertEqual(grip.y, first ? sequence.maxY + 1.5 : sequence.minY - 1.5, accuracy: 0.001)
                }
            }
        }
    }

    func testGroupedTabsAndMenuFitWithoutScrollingOrShiftingTheProgram() throws {
        for width: CGFloat in [720, 744, 834, 1024, 1194, 1280, 1366] {
            for side in [PanelDock.left, .right] {
                for percent in [36, 42, 48] {
                    let canvas = PanelLayout(size: CGSize(width: width, height: 450), rowFraction: 0.5,
                                             sideFraction: CGFloat(percent) / 168, timelineFirst: false)
                    var panels = PanelArrangement()
                    for pane in [EditorPane.project, .effects, .controls, .sequence] {
                        panels.move(pane, to: side)
                    }
                    let frames = canvas.frames(panels)
                    let group = try XCTUnwrap(panels.groups[side])
                    let strip = try XCTUnwrap(frames[side])
                    XCTAssertGreaterThanOrEqual(strip.width, CGFloat(group.count + 1) * 44)
                    for tab in group {
                        panels.reveal(tab)
                        XCTAssertEqual(canvas.frames(panels), frames)
                    }
                }
            }
        }
    }

    func testFiveColumnToolsAndPlaybackRemainReachable() throws {
        var panels = PanelArrangement()
        _ = try XCTUnwrap(panels.insertColumn(.effects, at: 1))
        _ = try XCTUnwrap(panels.insertColumn(.sequence, at: 4))
        let canvas = PanelLayout(size: CGSize(width: 720, height: 450), rowFraction: 0.5,
                                 sideFraction: 0.25, timelineFirst: false)
        let frames = canvas.frames(panels)
        let width = try XCTUnwrap(frames[try XCTUnwrap(panels.dock(of: .sequence))]).width
        XCTAssertEqual(width, 141.6, accuracy: 0.001)
        XCTAssertTrue(PanelLayout.scrollsTransport(width: width))
        XCTAssertTrue(PanelLayout.pinsExport(available: width - 44))
        XCTAssertFalse(PanelLayout.pinsExport(available: width - 44 - 44))
        // A 320-point phone can keep Export pinned even in a nested sequence.
        XCTAssertTrue(PanelLayout.pinsExport(available: (320 - 44) * 0.70))
        XCTAssertFalse(PanelLayout.scrollsTransport(width: 320))
    }

    func testDraggedMiddleRowStaysStableAcrossShortWindowBoundary() throws {
        for first in [false, true] {
            let panels = PanelArrangement()
            func layout(_ height: CGFloat) -> PanelLayout {
                PanelLayout(size: CGSize(width: 1024, height: height), rowFraction: 0.5,
                            sideFraction: 0.25, timelineFirst: first)
            }
            let map = layout(740).dropMap(.effects, in: panels, standardWidth: nil)
            let plan = try XCTUnwrap(map.insertions.first { $0.result.active(.middle) == .effects })
            let line = try XCTUnwrap(plan.divider)
            let dropped = try XCTUnwrap(map.landing(at: CGPoint(x: line.midX, y: line.midY)))
            XCTAssertEqual(dropped.result, plan.result)
            let grouped = dropped.result
            // 136 for Program, 89 for Effects, 232 for Sequence and two 3-point gutters.
            let normal = layout(463).frames(grouped)
            let shorter = layout(462).frames(grouped)
            for dock in [PanelDock.centre, .middle, .bottom] {
                let old = try XCTUnwrap(normal[dock])
                let new = try XCTUnwrap(shorter[dock])
                XCTAssertEqual(new.height, old.height, accuracy: 1)
                XCTAssertEqual(new.minY, old.minY, accuracy: 1)
            }
            for height: CGFloat in [240, 267, 300, 390, 446, 447, 462, 463, 620] {
                let frames = layout(height).frames(grouped)
                let rows = try [PanelDock.centre, .middle, .bottom].map { try XCTUnwrap(frames[$0]) }
                XCTAssertEqual(rows.reduce(6) { $0 + $1.height }, height, accuracy: 0.001)
                XCTAssertTrue(rows.allSatisfy { $0.height >= min(89, (height - 6) / 3) })
            }
        }
    }

    func testRowsFollowActualFrameAcrossClampedDockSizesAndOrder() throws {
        for first in [false, true] {
            for height: CGFloat in [300, 410, 540, 800] {
                for middle in [false, true] {
                    var panels = PanelArrangement()
                    if middle { panels.move(.effects, to: .middle) }
                    let size = CGSize(width: 1100, height: height)
                    let layout = PanelLayout(size: size, rowFraction: 0.5, sideFraction: 0.25, timelineFirst: first)
                    let split = PanelSplit(direction: .rows, layout: layout, panels: panels)
                    guard let point = split.origin else {
                        let lo = try XCTUnwrap(split.grip(40))
                        let hi = try XCTUnwrap(split.grip(60))
                        XCTAssertEqual(lo.y, hi.y, accuracy: 1)
                        continue
                    }
                    let drag = PanelSplit.Drag(split, from: point)
                    XCTAssertEqual(drag.destination(.zero).percent, 50)
                    for dy: CGFloat in [-190, -20, 0, 40, 180] {
                        let next = drag.destination(CGSize(width: -900, height: dy))
                        XCTAssertTrue(split.limits.contains(next.percent))
                        let changed = PanelLayout(size: size, rowFraction: CGFloat(next.percent) / 100,
                                                  sideFraction: 0.25, timelineFirst: first)
                        let row = try XCTUnwrap(changed.frames(panels)[.centre])
                        XCTAssertEqual(next.point.y, first ? row.minY - 1.5 : row.maxY + 1.5, accuracy: 0.01)
                        XCTAssertGreaterThanOrEqual((next.point.y - point.y) * dy, 0)
                    }
                }
            }
        }
    }

    func testPhoneAndTabletSidesMirrorWhenReordered() throws {
        for reverse in [false, true] {
            let layout = PanelLayout(size: CGSize(width: 840, height: 330), rowFraction: 0.5, sideFraction: 0.25,
                                     timelineFirst: reverse)
            let phone = PanelSplit(direction: .phoneColumns, layout: layout, panels: nil)
            let point = try XCTUnwrap(phone.origin)
            let sequence = layout.sequenceFrame(sideBySide: true)
            XCTAssertEqual(point.x, reverse ? sequence.maxX + 1.5 : sequence.minX - 1.5)
            let motion = CGSize(width: 42, height: -300)
            XCTAssertEqual(PanelSplit.Drag(phone, from: point).destination(motion).percent, reverse ? 45 : 55)
            for panels in [nil, PanelArrangement()] {
                let side = PanelSplit(direction: reverse ? .right : .left, layout: layout, panels: panels)
                let drag = PanelSplit.Drag(side, from: try XCTUnwrap(side.origin))
                let result = drag.destination(motion)
                XCTAssertGreaterThan(result.point.x, drag.origin.x)
                XCTAssertEqual(result.percent < side.value, reverse)
            }
        }
    }

    func testFloatingAndNarrowSequenceKeepRecordingControlsInsideWorkspace() throws {
        let size = CGSize(width: 980, height: 630)
        let bounds = CGRect(origin: .zero, size: size)
        let layout = PanelLayout(size: size, rowFraction: 0.5, sideFraction: 0.25, timelineFirst: false)
        var panels = PanelArrangement()
        XCTAssertEqual(layout.recordingFrame(in: panels), layout.frames(panels)[.bottom])
        panels.move(.sequence, to: .left)
        XCTAssertNil(PanelSplit(direction: .rows, layout: layout, panels: panels).origin)
        let compact = layout.recordingFrame(in: panels)
        XCTAssertTrue(bounds.contains(compact))
        XCTAssertGreaterThanOrEqual(compact.width, 300)
        panels.float(.sequence)
        panels.place(.sequence, frame: CGRect(x: -72, y: -21, width: 1100, height: 430))
        let floating = layout.recordingFrame(in: panels)
        XCTAssertEqual(floating, panels.frame(for: .sequence, in: size))
        XCTAssertTrue(bounds.contains(floating))
        panels.float(.controls)
        XCTAssertNil(PanelSplit(direction: .right, layout: layout, panels: panels).origin)
    }
}
