import EditorCore
import Foundation

/// Scroll offsets measure the time under the fixed playhead. Half a viewport of
/// padding at each end lets the first and last frame reach the same point.
struct TimelineScale {
    var rate: FrameRate
    var duration: Time
    var pointsPerSecond: CGFloat = 72

    func x(_ time: Time) -> CGFloat { CGFloat(time.seconds) * pointsPerSecond }

    func time(_ x: CGFloat) -> Time {
        rate.snap(Time(seconds: Double(x / pointsPerSecond))).clamped(.zero, duration)
    }

    mutating func zoom(from initial: CGFloat, by factor: CGFloat) {
        // Long sequences can fit below the normal minimum. Pinching back in stays continuous.
        pointsPerSecond = min(2048, max(min(4, initial), initial * factor))
    }

    func fittedScale(width: CGFloat, around position: Time) -> CGFloat {
        // With a centred playhead the longer side must fit in half of the viewport.
        let longest = max(position, duration - position)
        guard width > 0, longest > .zero else { return pointsPerSecond }
        return min(2048, width / 2 / CGFloat(longest.seconds))
    }

    var tickFrames: Int64 {
        let minimum = 100 * rate.framesPerSecond / Double(pointsPerSecond)
        return [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1200, 1800, 3600]
            .first { Double($0) >= minimum } ?? Int64(minimum.rounded(.up))
    }

    // Clips on each track are sorted and never overlap.
    func visible(_ clips: [Clip], in window: Range<CGFloat>) -> ArraySlice<Clip> {
        var low = 0, high = clips.count
        while low < high {
            let mid = low + (high - low) / 2
            if x(clips[mid].end) <= window.lowerBound { low = mid + 1 } else { high = mid }
        }
        var end = low
        while end < clips.count && x(clips[end].start) < window.upperBound { end += 1 }
        return clips[low..<end]
    }
}
