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

    func testLongTimelineAtFractionalAndHighFrameRatesStaysWithinSnapOrHalfAFrame() throws {
        for rate in [FrameRate.ntsc24, .ntsc30, .fps60, FrameRate(120)] {
            var project = Project(name: "Long edit", settings: ProjectSettings(frameRate: rate))
            let clip = Clip(mediaID: UUID(), start: rate.snap(Time(seconds: 12000)),
                            duration: rate.snap(Time(seconds: 15000)))
            project.tracks = [Track(kind: .video, name: "V1", clips: [clip])]
            for zoom: CGFloat in [0.125, 4, 72, 2048] {
                let scale = TimelineScale(rate: rate, duration: project.duration, pointsPerSecond: zoom)
                let start = CGPoint(x: scale.x(clip.start), y: 0)
                let grab = CGPoint(x: compact.midX, y: compact.midY)
                for mode in [TimelineDrag.Mode.move, .start, .end] {
                    let base = mode == .end ? clip.end : clip.start
                    let head = rate.snap(base + Time(seconds: Double(132 / zoom)))
                    var drag = try XCTUnwrap(TimelineDrag(mode: mode, id: clip.id, origin: grab,
                                                          project: project, scale: scale, playhead: head))
                    _ = drag.prepare(in: project, selected: [], playhead: head, beats: false)
                    var edit = TimelineEdgeScroll(viewport: compact,
                                                  content: CGSize(width: compact.width + scale.x(project.duration),
                                                                  height: compact.height),
                                                  offset: start, grab: grab, allowsRows: false)
                    var snapped = false
                    for x in [compact.maxX - 4, compact.minX + 4] {
                        edit.aim(at: CGPoint(x: x, y: grab.y))
                        for _ in 0..<120 {
                            edit.advance(seconds: 1.0 / 120)
                            let displayed = CGPoint(x: (edit.offset.x * 2).rounded() / 2, y: 0)
                            let time = drag.target(at: edit.dragX(at: x, displayed: displayed))
                            snapped = snapped || time == head
                            XCTAssertEqual(rate.snap(time), time)
                            let actual = grab.x + scale.x(time - base) - (displayed.x - start.x)
                            XCTAssertEqual(actual, x, accuracy: max(8, scale.x(rate.frame) / 2) + 0.001)
                        }
                    }
                    XCTAssertTrue(snapped)
                }
            }
        }
    }

    func testAudioCannotCrossIntoVideoOrLockedLanesAtTheEdge() throws {
        var project = Project(name: "Lanes")
        let clip = Clip(mediaID: UUID(), start: Time(seconds: 3), duration: Time(seconds: 1))
        let lane = Track(kind: .audio, name: "Mic", clips: [clip])
        var locked = Track(kind: .audio, name: "Music")
        locked.locked = true
        let rows = [Track(kind: .video, name: "Video"), lane, locked]
        project.tracks = rows
        let scale = TimelineScale(rate: .fps30, duration: project.duration)
        let grab = CGPoint(x: compact.midX, y: compact.midY)
        let drag = try XCTUnwrap(TimelineDrag(mode: .move, id: clip.id, origin: grab,
                                              project: project, scale: scale, playhead: .zero))
        let placement = try XCTUnwrap(TimelinePlacement(drag: drag, ids: [clip.id], rows: rows, copying: true))
        var edit = gesture(compact, grab: grab, rows: true)
        for row in [0, 2] {
            let finger = CGPoint(x: compact.maxX - 6, y: row == 0 ? compact.minY + 4 : compact.maxY - 4)
            edit.aim(at: finger)
            for _ in 0..<30 { edit.advance(seconds: 1.0 / 60) }
            let x = edit.dragX(at: finger.x, displayed: edit.offset)
            XCTAssertFalse(drag.preview(at: x, destination: rows[row]).valid)
            XCTAssertFalse(placement.landing(drag: drag, x: x, row: row, rows: rows).valid)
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
