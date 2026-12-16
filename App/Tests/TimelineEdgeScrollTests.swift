import EditorCore
import XCTest
@testable import Editor

final class TimelineEdgeScrollTests: XCTestCase {
    private let compact = CGRect(x: 88, y: 44, width: 210, height: 88)

    private func gesture(_ view: CGRect, grab: CGPoint, rows: Bool = false) -> TimelineEdgeScroll {
        TimelineEdgeScroll(viewport: view, content: CGSize(width: view.width + 1200, height: view.height + 300),
                           offset: CGPoint(x: 600, y: 100), grab: grab, allowsRows: rows)
    }

    func testNoScrollOnHoldJitterCentreOrLeavingViewport() {
        let point = CGPoint(x: compact.maxX - 9, y: compact.midY)
        var edit = gesture(compact, grab: point, rows: true)
        for aim in [point, CGPoint(x: point.x + 5, y: point.y - 5),
                    CGPoint(x: compact.midX, y: compact.midY),
                    CGPoint(x: compact.minX - 1, y: compact.midY),
                    CGPoint(x: compact.minX + 1, y: compact.minY - 1)] {
            edit.aim(at: aim)
            XCTAssertFalse(edit.moving)
            edit.advance(seconds: 1.0 / 60)
            XCTAssertEqual(edit.offset, edit.start)
        }
    }

    func testReturningToGrabNearTheEdgeCanReverseScrolling() {
        let grab = CGPoint(x: compact.minX + 10, y: compact.midY)
        var edit = gesture(compact, grab: grab)
        edit.aim(at: CGPoint(x: compact.maxX - 10, y: grab.y))
        for _ in 0..<60 { edit.advance(seconds: 1.0 / 60) }
        let right = edit.offset.x
        XCTAssertGreaterThan(right, edit.start.x)
        edit.aim(at: grab)
        XCTAssertTrue(edit.moving)
        edit.advance(seconds: 1.0 / 60)
        XCTAssertLessThan(edit.offset.x, right)
        edit.aim(at: CGPoint(x: compact.midX, y: compact.midY))
        XCTAssertFalse(edit.moving)
    }

    func testScrollStopsAtBothEndsAndRowChangesOnlyForMoves() {
        let origin = CGPoint(x: compact.midX, y: compact.midY)
        for rows in [false, true] {
            var edit = gesture(compact, grab: origin, rows: rows)
            for sign: CGFloat in [1, -1] {
                edit.aim(at: CGPoint(x: origin.x + sign * (compact.width / 2 - 1),
                                     y: origin.y + sign * (compact.height / 2 - 1)))
                XCTAssertTrue(edit.moving)
                for _ in 0..<1200 { edit.advance(seconds: 1.0 / 120) }
                XCTAssertFalse(edit.moving)
                XCTAssertEqual(edit.offset.x, sign == 1 ? 1200 : 0)
                XCTAssertEqual(edit.offset.y, rows ? (sign == 1 ? 300 : 0) : edit.start.y)
            }
        }
    }

    func testDisplayedOffsetKeepsGrabAtTheFingerThroughReversal() throws {
        for view in [compact, CGRect(x: 94, y: 44, width: 1080, height: 250)] {
            let origin = CGPoint(x: view.midX, y: view.midY)
            var edit = gesture(view, grab: origin)
            var project = Project(name: "Drag")
            let clip = Clip(mediaID: UUID(), start: Time(seconds: 30), duration: Time(seconds: 10))
            project.tracks = [Track(kind: .video, name: "Video", clips: [clip])]
            let scale = TimelineScale(rate: .ntsc30, duration: Time(seconds: 80), pointsPerSecond: 72)
            for mode in [TimelineDrag.Mode.move, .start, .end] {
                let drag = try XCTUnwrap(TimelineDrag(mode: mode, id: clip.id, origin: origin,
                                                      project: project, scale: scale, playhead: .zero))
                let initial = mode == .end ? clip.end : clip.start
                for side in [view.maxX - 4, view.minX + 4] {
                    edit.aim(at: CGPoint(x: side, y: origin.y))
                    for _ in 0..<100 {
                        edit.advance(seconds: 1.0 / 120)
                        let displayed = CGPoint(x: edit.offset.x.rounded(), y: edit.offset.y)
                        let time = drag.target(at: edit.dragX(at: side, displayed: displayed))
                        let actual = origin.x + scale.x(time - initial) - (displayed.x - edit.start.x)
                        XCTAssertEqual(actual, side, accuracy: scale.x(scale.rate.frame) / 2 + 0.001)
                    }
                }
            }
        }
    }

    func testSpeedRampsAndDelayedCallbacksCannotJump() {
        let view = CGRect(x: 94, y: 44, width: 800, height: 300)
        let start = CGPoint(x: view.midX, y: view.midY)
        func run(_ fps: Int, inset: CGFloat) -> CGFloat {
            var edit = gesture(view, grab: start)
            edit.aim(at: CGPoint(x: view.maxX - inset, y: start.y))
            for _ in 0..<fps { edit.advance(seconds: 1 / Double(fps)) }
            return edit.offset.x - edit.start.x
        }
        XCTAssertEqual(run(60, inset: 4), run(120, inset: 4), accuracy: 0.001)
        XCTAssertGreaterThan(run(60, inset: 4), run(60, inset: 32))
        XCTAssertLessThanOrEqual(run(1, inset: 1), 460.0 / 30)
    }
}
