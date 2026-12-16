import EditorCore
import Foundation

/// A moving ruler changes the membership of a button only when a mark
/// enters or leaves the viewport, or the edge clamps merge two groups.
struct TimelineMarkerWindow {
    let strip: TimelineTickWindow
    let groups: [[Marker]]
    private let markers: [Marker]
    private let offset: CGFloat
    private let lower: CGFloat
    private let upper: CGFloat

    init(_ markers: [Marker], scale: TimelineScale, left: CGFloat, width: CGFloat) {
        strip = TimelineTickWindow(scale: scale, left: left, width: width)
        self.markers = markers
        offset = left
        var lo = 0, hi = markers.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if scale.x(markers[mid].time) < left { lo = mid + 1 } else { hi = mid }
        }

        var start = lo == 0 ? -CGFloat.infinity : scale.x(markers[lo - 1].time)
        var end = CGFloat.infinity
        var result: [[Marker]] = []
        var previous: CGFloat?
        for marker in markers.dropFirst(lo) {
            let x = scale.x(marker.time)
            if x - left > width {
                end = min(end, x - width)
                break
            }
            start = max(start, x - width)
            end = min(end, x)
            // Centres are clamped 22pt inside each edge. Marks at least
            // 44pt apart can still share a button if either centre is pushed
            // within 44pt of its neighbour (22 + 44 = 66).
            if let previous, width >= 88, x - previous >= 44 {
                for boundary in [x - 66, previous - (width - 66)] {
                    if boundary <= left { start = max(start, boundary) }
                    if boundary >= left { end = min(end, boundary) }
                }
            }
            if let previous, width < 88 || x - previous < 44 || x - left < 66 || previous - left > width - 66 {
                result[result.count - 1].append(marker)
            } else {
                result.append([marker])
            }
            previous = x
        }
        groups = result
        lower = start
        upper = end
    }

    func covers(_ markers: [Marker], scale: TimelineScale, left: CGFloat, width: CGFloat) -> Bool {
        (left == offset || (left > lower && left < upper)) &&
            strip.covers(scale: scale, left: left, width: width) && self.markers == markers
    }

    func frame(_ index: Int, scale: TimelineScale, left: CGFloat, width: CGFloat) -> CGRect {
        func start(_ group: [Marker]) -> CGFloat {
            let x = scale.x(group[0].time) - left
            return max(22, min(x, width - 22)) - 22
        }
        let group = groups[index]
        let x = start(group)
        let end = index + 1 < groups.count ? start(groups[index + 1]) : width
        let last = scale.x(group[group.count - 1].time) - left
        return CGRect(x: x, y: 0, width: max(44, min(end, last + 22) - x), height: 44)
    }
}
