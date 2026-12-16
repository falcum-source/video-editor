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
    func visible(_ clips: [Clip], in window: Range<CGFloat>,
                 limitingTo mounted: Range<Int>? = nil) -> ArraySlice<Clip> {
        let candidates = mounted?.clamped(to: clips.indices) ?? clips.indices
        var low = candidates.lowerBound, high = candidates.upperBound
        while low < high {
            let mid = low + (high - low) / 2
            if x(clips[mid].end) <= window.lowerBound { low = mid + 1 } else { high = mid }
        }
        var end = low
        while end < candidates.upperBound && x(clips[end].start) < window.upperBound { end += 1 }
        return clips[low..<end]
    }
}

/// The clip layout is stable while scrolling within the same 256-point sections and track rows.
struct TimelineClipWindow: Equatable {
    let span: Range<CGFloat>
    let rows: Range<Int>
    private let width: CGFloat
    private let rowHeight: CGFloat
    private let pointsPerSecond: CGFloat

    init(bounds: CGRect, rowHeight: CGFloat, rowCount: Int, pointsPerSecond: CGFloat) {
        width = bounds.width
        self.rowHeight = rowHeight
        self.pointsPerSecond = pointsPerSecond
        let left = bounds.minX - width / 2
        let lower = floor(left / 256) * 256
        let upper = ceil((left + width) / 256) * 256
        span = lower..<upper
        let first = Int(floor(bounds.minY / rowHeight))
        let end = Int(ceil(bounds.maxY / rowHeight))
        rows = (first..<end).clamped(to: 0..<rowCount)
    }
}

/// A pinch only stretches views mounted at its start. Hide the ones outside
/// the new span so they can return if the user reverses before lifting.
struct TimelinePinchVisibility {
    private var hidden: Set<UUID> = []

    mutating func recyclable(_ stale: Set<UUID>, pinching: Bool,
                             setHidden: (UUID, Bool) -> Void) -> Set<UUID> {
        let next: Set<UUID> = pinching ? stale : []
        for id in hidden where !next.contains(id) { setHidden(id, false) }
        for id in next where !hidden.contains(id) { setHidden(id, true) }
        hidden = next
        return pinching ? [] : stale
    }
}

/// Extra ticks on either side let playback translate one strip without rasterising
/// the labels on every frame. Recenter after a seek or before reaching the edge.
struct TimelineTickWindow: Equatable {
    let origin: CGFloat
    let width: CGFloat
    let rate: FrameRate
    let duration: Time
    let pointsPerSecond: CGFloat

    init(scale: TimelineScale, left: CGFloat, width: CGFloat) {
        origin = left - 256
        self.width = width + 512
        rate = scale.rate
        duration = scale.duration
        pointsPerSecond = scale.pointsPerSecond
    }

    func covers(scale: TimelineScale, left: CGFloat, width: CGFloat) -> Bool {
        self.width == width + 512 && rate == scale.rate && duration == scale.duration &&
        pointsPerSecond == scale.pointsPerSecond && left >= origin && left + width <= origin + self.width
    }
}

/// Cut buttons are children of the scroll view. UIKit already slides them with its content.
/// Until a button crosses an edge, its frame and accessibility visibility remain unchanged.
struct TimelineCutWindow {
    let bounds: CGRect
    let fadeIn: CGRect?
    let fadeOut: CGRect?
    let enabled: Bool
    private var lower = -CGFloat.infinity
    private var upper = CGFloat.infinity

    init(bounds: CGRect, fadeIn: CGRect?, fadeOut: CGRect?, enabled: Bool) {
        self.bounds = bounds
        self.fadeIn = fadeIn
        self.fadeOut = fadeOut
        self.enabled = enabled
    }

    mutating func include(_ rect: CGRect) {
        // Treat exact edge contacts as boundaries regardless of CGRect intersection semantics.
        for edge in [rect.minX - bounds.width, rect.maxX] {
            if edge <= bounds.minX { lower = max(lower, edge) }
            if edge >= bounds.minX { upper = min(upper, edge) }
        }
    }

    func covers(_ next: CGRect, fadeIn: CGRect?, fadeOut: CGRect?, enabled: Bool) -> Bool {
        self.enabled == enabled && bounds.size == next.size && bounds.minY == next.minY &&
            self.fadeIn == fadeIn && self.fadeOut == fadeOut &&
            (next.minX == bounds.minX || (next.minX > lower && next.minX < upper))
    }
}
