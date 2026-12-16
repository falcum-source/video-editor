import EditorCore
import Foundation

/// Positions belong to a mounted clip snapshot. A trim or other project edit
/// remounts the view even when the ID survives. Pinching only changes geometry.
struct TimelineDiamondIndex {
    private let times: [Time]

    init(_ clip: Clip) {
        times = KeyframeTrack.positions(in: clip).sorted()
    }

    func visible(scale: TimelineScale, left: CGFloat, width: CGFloat, selected: Bool) -> ArraySlice<Time> {
        guard selected, !times.isEmpty else { return [] }
        // Compare in the same point space as the path to retain both edge
        // diamonds even with a fractional timebase or a large scroll offset.
        func first(past boundary: CGFloat, inclusive: Bool) -> Int {
            var low = 0, high = times.count
            while low < high {
                let mid = low + (high - low) / 2
                let x = scale.x(times[mid]) - left
                if x < boundary || (inclusive && x == boundary) { low = mid + 1 }
                else { high = mid }
            }
            return low
        }
        return times[first(past: 0, inclusive: false)..<first(past: width, inclusive: true)]
    }
}
