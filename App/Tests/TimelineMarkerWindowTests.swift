import EditorCore
import Foundation
import XCTest
@testable import Editor

final class TimelineMarkerWindowTests: XCTestCase {
    private let scale = TimelineScale(rate: .fps60, duration: Time(seconds: 1800), pointsPerSecond: 64)

    /// Reference grouping from the original ribbon: every centre is clamped
    /// so the button always has a 44-point touch target inside the viewport.
    private func reference(_ markers: [Marker], left: CGFloat, width: CGFloat) -> ([[Marker]], [CGRect]) {
        var centers: [CGFloat] = []
        var visible: [[Marker]] = []
        var previous: CGFloat?
        for marker in markers {
            let x = scale.x(marker.time) - left
            guard x >= 0 && x <= width else { continue }
            let center = max(22, min(x, width - 22))
            if let last = previous, center - last < 44 {
                visible[visible.count - 1].append(marker)
            } else {
                centers.append(center)
                visible.append([marker])
            }
            previous = center
        }
        let frames = visible.indices.map { index -> CGRect in
            let start = centers[index] - 22
            let end = index + 1 < centers.count ? centers[index + 1] - 22 : width
            let last = visible[index].last.map { scale.x($0.time) - left } ?? centers[index]
            return CGRect(x: start, y: 0, width: max(44, min(end, last + 22) - start), height: 44)
        }
        return (visible, frames)
    }

    func testExactEdgesAdjacentDuplicatesAndReversals() throws {
        let marks = [0, 0, 12, 56, 113, 170, 219, 222, 284, 329, 404, 455, 502, 655, 655].map {
            Marker(time: Time(seconds: Double($0) / 64))
        }
        var drawn: TimelineMarkerWindow?
        let positions = Array(stride(from: CGFloat(-90), through: 702, by: 0.5))
        for width: CGFloat in [38, 88, 101, 220, 475] {
            for left in positions + positions.reversed() {
                if drawn?.covers(marks, scale: scale, left: left, width: width) != true {
                    drawn = TimelineMarkerWindow(marks, scale: scale, left: left, width: width)
                }
                let current = try XCTUnwrap(drawn)
                let (groups, frames) = reference(marks, left: left, width: width)
                XCTAssertEqual(current.groups, groups)
                XCTAssertEqual(current.groups.indices.map {
                    current.frame($0, scale: scale, left: left, width: width)
                }, frames)
            }
        }
    }

    func testMarkerEditsRateAndZoomInvalidateMenuAndImage() {
        var marks = [Marker(time: Time(seconds: 1))]
        let window = TimelineMarkerWindow(marks, scale: scale, left: 0, width: 400)
        XCTAssertTrue(window.covers(marks, scale: scale, left: 10, width: 400))
        var changed = scale
        changed.rate = .fps24
        XCTAssertFalse(window.covers(marks, scale: changed, left: 10, width: 400))
        changed = scale
        changed.pointsPerSecond *= 2
        XCTAssertFalse(window.covers(marks, scale: changed, left: 10, width: 400))
        marks[0].name = "Beat"
        XCTAssertFalse(window.covers(marks, scale: scale, left: 10, width: 400))
        marks[0].name = ""
        marks[0].color = .orange
        XCTAssertFalse(window.covers(marks, scale: scale, left: 10, width: 400))
        XCTAssertFalse(window.covers([], scale: scale, left: 10, width: 400))
    }

    func testDenseBeatMapReplayKeepsGroupsAndRenderStripBetweenEdges() {
        let marks = (0..<3600).map { Marker(time: Time(seconds: Double($0) / 2)) }
        let width: CGFloat = 1194
        var scale = scale
        scale.pointsPerSecond = 4
        var strip: TimelineTickWindow?
        var drawn: TimelineMarkerWindow?
        var icons = 0, fills = 0
        for tick in 0..<7200 {
            let left = scale.x(Time(seconds: Double(tick % 3600) / 120 + 800)) - width / 2
            if strip?.covers(scale: scale, left: left, width: width) != true {
                strip = TimelineTickWindow(scale: scale, left: left, width: width)
                fills += 1
            }
            if drawn?.covers(marks, scale: scale, left: left, width: width) != true {
                let next = TimelineMarkerWindow(marks, scale: scale, left: left, width: width)
                icons += next.groups.reduce(0) { $0 + $1.count }
                drawn = next
            }
        }
        XCTAssertEqual(fills, 1)
        XCTAssertLessThan(icons, 160_000) // Full redraws submitted 4,298,520 flags.
    }
}
