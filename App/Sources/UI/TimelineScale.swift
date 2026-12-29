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

    // Use the real clip interval to exclude gaps and enlarged hit areas.
    // Longer neighbours and the wrong side of a displaced grip keep their usual behaviour.
    func coveredClip(in clips: [Clip], at point: CGFloat, under grip: Range<CGFloat>,
                     beside selected: Clip, start: Bool, padding: CGFloat = 0) -> Clip? {
        guard grip.contains(point), let target = visible(clips, in: point..<point.nextUp, padding: padding).first,
              start ? target.end <= selected.start : target.start >= selected.end,
              padding + x(target.start) >= grip.lowerBound, padding + x(target.end) <= grip.upperBound else { return nil }
        return target
    }

    // Clips on each track are sorted and never overlap. For direct touches,
    // add padding here so subtracting it cannot round a tap into the prior clip.
    func visible(_ clips: [Clip], in window: Range<CGFloat>,
                 limitingTo mounted: Range<Int>? = nil, padding: CGFloat = 0) -> ArraySlice<Clip> {
        let candidates = mounted?.clamped(to: clips.indices) ?? clips.indices
        var low = candidates.lowerBound, high = candidates.upperBound
        while low < high {
            let mid = low + (high - low) / 2
            if padding + x(clips[mid].end) <= window.lowerBound { low = mid + 1 } else { high = mid }
        }
        var end = low
        while end < candidates.upperBound && padding + x(clips[end].start) < window.upperBound { end += 1 }
        return clips[low..<end]
    }
}

/// Keep a long clip's existing thumbnails and waveform until its mounted slice
/// approaches either edge. Crossing a grid line must not restart both requests.
struct TimelineClipWindow: Equatable {
    let span: Range<CGFloat>
    let rows: Range<Int>
    private let width: CGFloat
    private let rowHeight: CGFloat
    private let pointsPerSecond: CGFloat

    init(bounds: CGRect, rowHeight: CGFloat, rowCount: Int, pointsPerSecond: CGFloat,
         previous: TimelineClipWindow? = nil) {
        width = bounds.width
        self.rowHeight = rowHeight
        self.pointsPerSecond = pointsPerSecond
        let left = bounds.minX - width / 2
        let right = left + width
        // Aim for eight seconds across both edges. At low zoom each
        // extra point can mount many short clips, so use a smaller buffer.
        let buffer = min(384, max(288, pointsPerSecond * 8))
        let ahead = buffer - 64
        if let previous, previous.width == width, previous.pointsPerSecond == pointsPerSecond {
            // A 44-point cut button can enter before the clip itself. Keep at
            // least 32 points mounted and leave room for a small reversal.
            if left < previous.span.lowerBound + 32 {
                span = (left - ahead)..<(right + 64)
            } else if right > previous.span.upperBound - 32 {
                span = (left - 64)..<(right + ahead)
            } else {
                span = previous.span
            }
        } else {
            span = (left - buffer / 2)..<(right + buffer / 2)
        }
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
    private struct Axis {
        var lower = -CGFloat.infinity
        var upper = CGFloat.infinity

        mutating func include(edge: CGFloat, offset: CGFloat) {
            if edge <= offset { lower = max(lower, edge) }
            if edge >= offset { upper = min(upper, edge) }
        }

        func covers(_ next: CGFloat, from offset: CGFloat) -> Bool {
            next == offset || (next > lower && next < upper)
        }
    }

    private var horizontal = Axis()
    private var vertical = Axis()

    init(bounds: CGRect, fadeIn: CGRect?, fadeOut: CGRect?, enabled: Bool) {
        self.bounds = bounds
        self.fadeIn = fadeIn
        self.fadeOut = fadeOut
        self.enabled = enabled
    }

    mutating func include(_ rect: CGRect) {
        // Treat exact edge contacts as boundaries regardless of CGRect intersection semantics.
        horizontal.include(edge: rect.minX - bounds.width, offset: bounds.minX)
        horizontal.include(edge: rect.maxX, offset: bounds.minX)
        vertical.include(edge: rect.minY - bounds.height, offset: bounds.minY)
        vertical.include(edge: rect.maxY, offset: bounds.minY)
    }

    func covers(_ next: CGRect, fadeIn: CGRect?, fadeOut: CGRect?, enabled: Bool) -> Bool {
        guard self.enabled == enabled else { return false }
        // Newly mounted cuts start hidden, so a pinch only needs to hide
        // the old targets once. A visible fade can displace a button.
        guard enabled else { return true }
        return bounds.size == next.size && self.fadeIn == fadeIn && self.fadeOut == fadeOut &&
            (bounds.minY == next.minY || (fadeIn == nil && fadeOut == nil)) &&
            vertical.covers(next.minY, from: bounds.minY) && horizontal.covers(next.minX, from: bounds.minX)
    }
}

/// Nominal seconds match FrameRate.timecode, including non-drop NTSC. Every
/// mark still lands on a real frame. Only enumerate the cached ruler window.
struct TimelineTickPlan {
    let major: Int64
    let minor: Int64

    init(_ scale: TimelineScale) {
        let nominal = max(1, Int64(scale.rate.framesPerSecond.rounded()))
        let pitch = max(1e-12, scale.x(scale.rate.frame))
        let second = CGFloat(nominal) * pitch
        if second >= 100 {
            // Choose exact subdivisions whenever possible. At 25/50 fps a
            // ten-frame step avoids a nearly 500 pt hole between labels.
            let steps: [Int64] = [1, 2, 3, 4, 5, 6, 8, 10, 12, 15, 20, 24, 30, 40, 60]
            major = steps.first { (nominal % $0 == 0 || ($0 == 10 && nominal == 25))
                && CGFloat($0) * pitch >= 100 } ?? nominal
        } else {
            let steps: [Int64] = [2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600]
            let seconds = steps.first { CGFloat($0) * second >= 100 } ??
                Int64(ceil(100 / second / 3600)) * 3600
            major = seconds * nominal
        }
        if pitch >= 7 {
            minor = 1
        } else {
            let interval = major
            let parts: [Int64] = [20, 16, 15, 12, 10, 8, 6, 5, 4, 3, 2]
            let count = parts.first { interval % $0 == 0 && CGFloat(interval / $0) * pitch >= 7 } ?? 1
            minor = interval / count
        }
    }

    func draw(scale: TimelineScale, left: CGFloat, width: CGFloat,
              mark: (CGFloat, CGFloat, String?) -> Void) {
        let first = scale.rate.frameIndex(at: scale.time(left)) / major * major
        let last = scale.rate.frameIndex(at: scale.time(left + width))
        for index in stride(from: first, through: last, by: Int(minor)) {
            let time = scale.rate.time(ofFrame: index)
            let x = scale.x(time) - left
            guard x >= -100, x <= width else { continue }
            if index % major == 0 {
                mark(x, 8, scale.rate.timecode(time))
            } else if x >= 0 {
                let halfway = major.isMultiple(of: 2) && index % major == major / 2
                mark(x, halfway ? 6 : 3, nil)
            }
        }
    }
}
