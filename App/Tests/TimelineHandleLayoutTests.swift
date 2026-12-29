import EditorCore
import XCTest
@testable import Editor

final class TimelineHandleLayoutTests: XCTestCase {
    func testCoveredNeighboursUseRealEdgesAndCurrentZoom() {
        for rate in FrameRate.standard {
            let item = UUID()
            let left = Clip(mediaID: item, start: rate.time(ofFrame: 59), duration: rate.frame)
            let selected = Clip(mediaID: item, start: left.end, duration: rate.time(ofFrame: 90))
            let right = Clip(mediaID: item, start: selected.end, duration: rate.frame)
            let long = Clip(mediaID: item, start: right.end, duration: selected.duration)
            let clips = [left, selected, right, long]
            for zoom: CGFloat in [4, 72, 2048] {
                let scale = TimelineScale(rate: rate, duration: long.end, pointsPerSecond: zoom)
                for start in [false, true] {
                    let neighbour = start ? left : right
                    let cut = scale.x(start ? selected.start : selected.end)
                    let grip = (cut - 22)..<(cut + 22)
                    let middle = (scale.x(neighbour.start) + scale.x(neighbour.end)) / 2
                    let expected = zoom == 2048 ? nil : neighbour.id
                    XCTAssertEqual(scale.coveredClip(in: clips, at: middle, under: grip,
                                                      beside: selected, start: start)?.id, expected)
                    XCTAssertNil(scale.coveredClip(in: clips, at: middle, under: grip,
                                                   beside: selected, start: !start))
                    XCTAssertNil(scale.coveredClip(in: clips, at: cut + (start ? 0.01 : -0.01), under: grip,
                                                   beside: selected, start: start))
                    XCTAssertNil(scale.coveredClip(in: [selected], at: middle, under: grip,
                                                   beside: selected, start: start))
                }
            }
            let scale = TimelineScale(rate: rate, duration: long.end)
            let cut = scale.x(right.start)
            let grip = (cut - 22)..<(cut + 22)
            XCTAssertEqual(scale.coveredClip(in: clips, at: cut, under: grip, beside: selected, start: false)?.id,
                           right.id)
            XCTAssertNil(scale.coveredClip(in: clips, at: scale.x(right.end), under: grip,
                                           beside: selected, start: false))
        }
    }

    func testCoveredClipUsesTheExactPlayheadAtBothEdges() {
        let rate = FrameRate.ntsc24
        let item = UUID()
        let left = Clip(mediaID: item, start: .zero, duration: rate.frame)
        let selected = Clip(mediaID: item, start: left.end, duration: rate.time(ofFrame: 16))
        let right = Clip(mediaID: item, start: selected.end, duration: rate.frame)
        let scale = TimelineScale(rate: rate, duration: right.end)
        let padding: CGFloat = 151 // Half the scrolling width on a phone.
        func hit(_ x: CGFloat, start: Bool) -> UUID? {
            scale.coveredClip(in: [left, selected, right], at: x, under: (x - 22)..<(x + 22),
                              beside: selected, start: start, padding: padding)?.id
        }
        let first = padding + scale.x(selected.start)
        let last = padding + scale.x(selected.end)
        XCTAssertEqual(hit(first.nextDown, start: true), left.id)
        XCTAssertNil(hit(first, start: true))
        XCTAssertNil(hit(last.nextDown, start: false))
        XCTAssertEqual(hit(last, start: false), right.id)
    }

    func testHeaderAndBothHandleRowsStayReachableAtSequenceMinimum() throws {
        let height = PanelLayout.contentHeight(.sequence) - 44 - 56 - 44
        for gutter: CGFloat in [88, 94] {
            let view = CGRect(x: gutter, y: 44, width: 210, height: height)
            for row: CGFloat in [0, 35, 46, height] {
                let layout = try XCTUnwrap(TimelineHandleLayout(viewport: view, rowCenter: view.minY + row, fades: true))
                let fade = try XCTUnwrap(layout.fadeTop)
                XCTAssertGreaterThanOrEqual(fade, view.minY)
                XCTAssertLessThanOrEqual(fade + 44, layout.trimTop)
                XCTAssertLessThanOrEqual(layout.trimTop + 44, view.maxY)
                for inset: CGFloat in [0, 1, 12, 21, 22, 65] {
                    let pair = layout.centers(view.minX + inset, view.maxX - inset)
                    XCTAssertGreaterThanOrEqual(try XCTUnwrap(pair.left) - 22, view.minX)
                    XCTAssertLessThanOrEqual(try XCTUnwrap(pair.right) + 22, view.maxX)
                }
            }
        }
    }

    func testShortClipOrTouchingFadesStillHaveTwoDistinctTargets() throws {
        let view = CGRect(x: 88, y: 44, width: 216, height: 120)
        let layout = try XCTUnwrap(TimelineHandleLayout(viewport: view, rowCenter: 90, fades: true))
        for cut in [view.minX, view.minX + 3, view.midX, view.maxX - 2, view.maxX] {
            let pair = layout.centers(cut, cut)
            let first = try XCTUnwrap(pair.left), last = try XCTUnwrap(pair.right)
            XCTAssertGreaterThanOrEqual(first - 22, view.minX)
            XCTAssertGreaterThanOrEqual(last - first, 44)
            XCTAssertLessThanOrEqual(last + 22, view.maxX)
        }
        XCTAssertNil(layout.centers(view.minX - 1, view.midX).left)
        XCTAssertNil(layout.centers(view.midX, view.maxX + 1).right)
        XCTAssertEqual(layout.centers(view.minX - 1, view.midX).right, view.midX)
    }

    func testShortSelectedClipStillHasRoomToTapOrHoldBetweenBothRows() throws {
        for width: CGFloat in [132, 232, 305, 626, 1186] {
            let viewport = CGRect(x: 88, y: 44, width: width, height: 132)
            let layout = try XCTUnwrap(TimelineHandleLayout(viewport: viewport, rowCenter: 79, fades: true))
            for pixels: CGFloat in [2.4, 12, 36, 44, 72, 87] {
                let left = viewport.midX - pixels / 2, right = viewport.midX + pixels / 2
                let body = try XCTUnwrap(layout.bodyCenter(left: left, right: right))
                for pair in [layout.centers(left, right, clearing: body),
                             layout.centers(left, left, clearing: body),
                             layout.centers(right, right, clearing: body)] {
                    let start = try XCTUnwrap(pair.left), end = try XCTUnwrap(pair.right)
                    XCTAssertGreaterThanOrEqual(start - 22, viewport.minX)
                    XCTAssertLessThanOrEqual(end + 22, viewport.maxX)
                    XCTAssertLessThanOrEqual(start + 22, body - 22)
                    XCTAssertGreaterThanOrEqual(end - 22, body + 22)
                }
            }
            XCTAssertNil(layout.bodyCenter(left: viewport.midX - 44, right: viewport.midX + 44))
            XCTAssertNil(layout.bodyCenter(left: viewport.minX, right: viewport.minX + 2))
            XCTAssertNil(layout.bodyCenter(left: viewport.maxX - 2, right: viewport.maxX))
            let center = viewport.minX + 46
            let body = try XCTUnwrap(layout.bodyCenter(left: center - 2, right: center + 2))
            let pair = layout.centers(center - 2, center + 2, clearing: body)
            XCTAssertEqual(try XCTUnwrap(pair.left) - 22, viewport.minX)
            XCTAssertEqual(try XCTUnwrap(pair.right) - 22, center + 2)
        }
    }

    func testShortViewportKeepsEdgeTrimsInTheSelectedRow() throws {
        let view = CGRect(x: 88, y: 44, width: 210, height: 72)
        for fades in [true, false] {
            let layout = try XCTUnwrap(TimelineHandleLayout(viewport: view, rowCenter: view.minY + 46, fades: fades))
            XCTAssertNil(layout.fadeTop)
            XCTAssertEqual(layout.trimTop + 22, view.minY + 46)
            XCTAssertLessThanOrEqual(layout.trimTop + 44, view.maxY)
        }
        XCTAssertNil(TimelineHandleLayout(viewport: view, rowCenter: view.minY - 1, fades: false))
    }
}
