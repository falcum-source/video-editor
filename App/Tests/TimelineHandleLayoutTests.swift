import XCTest
@testable import Editor

final class TimelineHandleLayoutTests: XCTestCase {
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
