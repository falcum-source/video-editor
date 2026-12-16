import EditorCore
import Foundation

/// Positions belong to a mounted clip snapshot. A trim or other project edit
/// remounts the view even when the ID survives. Pinching only changes geometry.
struct TimelineDiamondIndex {
    /// Only keyed clips retain a snapshot. Release it after the first
    /// selection, and reuse just the sorted times for pinches and reselects.
    private final class Storage {
        private var build: (() -> [Time])?
        private(set) var times: [Time] = []

        init(_ build: @escaping () -> [Time]) { self.build = build }

        var pending: Bool { build != nil }

        func prepare() {
            guard let build else { return }
            times = build()
            self.build = nil
        }
    }

    private let storage: Storage?
    var pending: Bool { storage?.pending == true }

    init(_ clip: Clip) {
        let channels = KeyframeTrack.channels(in: clip)
        storage = channels.isEmpty ? nil : Storage { KeyframeTrack.positions(channels, in: clip).sorted() }
    }

    func visible(scale: TimelineScale, left: CGFloat, width: CGFloat, selected: Bool) -> ArraySlice<Time> {
        guard selected, let storage else { return [] }
        storage.prepare()
        let times = storage.times
        guard !times.isEmpty else { return [] }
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
