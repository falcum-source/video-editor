import EditorCore
import Foundation

/// All x coordinates are timeline times. Preserve subframe positions on
/// retimed material, snapping the *change* just as moveKeyframes does.
enum KeyframeGraphWindow {
    static func focus(_ time: Time, duration: Time, in clip: TimeRange, rate: FrameRate) -> TimeRange {
        let length = min(clip.duration, max(rate.frame.scaled(by: 2), duration))
        let start = (time.clamped(clip.start, clip.end) - length.scaled(by: 0.5)).clamped(clip.start, clip.end - length)
        return TimeRange(start: start, duration: length)
    }

    /// An empty-space tap chooses a frame for paste. Snapping first and
    /// clamping to a fractional window edge lets paste snap a second time
    /// into an invisible frame outside the window.
    static func frame(at time: Time, in window: TimeRange, rate: FrameRate) -> Time {
        let first = rate.ceil(window.start), last = rate.floor(window.end)
        guard first <= last else { return time.clamped(window.start, window.end) }
        return rate.snap(time).clamped(first, last)
    }

    static func offset(from key: Time, to target: Time, in window: TimeRange, rate: FrameRate) -> Time {
        rate.snap(target - key).clamped(rate.ceil(window.start - key), rate.floor(window.end - key))
    }

    /// Slow motion can map several timeline flicks to one source flick. Inverting that
    /// rounded source time can put an end key just past the trim, or in the previous
    /// timecode frame. Only use a frame or view edge if it shows the exact same source.
    static func position(_ time: Time, source: Time? = nil, clip: Clip, rate: FrameRate) -> Time {
        if clip.freeze { return clip.start }
        let frame = rate.snap(time)
        if frame == time, (clip.start...clip.end).contains(time) { return time }
        let original = source ?? clip.sourceTime(at: time)
        if (clip.start...clip.end).contains(frame), clip.sourceTime(at: frame) == original { return frame }
        let edge = time.clamped(clip.start, clip.end)
        if edge != time, clip.sourceTime(at: edge) == original { return edge }
        return time
    }

    /// A frame step applies to the inverse source time. After rounding, the
    /// accepted key may lie a few flicks beyond a zoom edge. Preserve its true
    /// time and shift the viewport just far enough to keep it reachable.
    static func following(_ time: Time, in range: TimeRange) -> TimeRange {
        let start = range.start.clamped(time - range.duration, time)
        return TimeRange(start: start, duration: range.duration)
    }

    /// Navigation includes keys outside the zoom window, never outside the trim.
    static func visible(_ graph: KeyframeGraph, clip: Clip, rate: FrameRate) -> [KeyframeGraphKey] {
        let source = clip.sourceRange
        let keys = graph.keyframes.compactMap { raw -> KeyframeGraphKey? in
            guard (source.start...source.end).contains(raw.sourceTime) else { return nil }
            var key = raw
            key.time = position(raw.time, source: raw.sourceTime, clip: clip, rate: rate)
            return (clip.start...clip.end).contains(key.time) ? key : nil
        }
        return clip.reversed ? Array(keys.reversed()) : keys
    }

    static func bounds(_ graph: KeyframeGraph, range: TimeRange, selection: Time?, property: KeyframedProperty,
                       limits: ClosedRange<Double>?) -> ClosedRange<Double> {
        var low = graph.samples.first?.value ?? 0
        var high = low
        func include(_ value: Double) {
            low = min(low, value)
            high = max(high, value)
        }
        for sample in graph.samples { include(sample.value) }
        // Handles outside the view are neither drawn nor part of its y scale.
        for key in graph.keyframes where (range.start...range.end).contains(key.time) {
            include(key.value)
            if key.time == selection {
                for handle in [key.inHandle, key.outHandle].compactMap({ $0 })
                where (range.start...range.end).contains(handle.time) {
                    include(handle.value)
                }
            }
        }
        guard low == high, !graph.showsPathDistance, let limits, limits.contains(low) else { return low...high }
        // A flat curve, including a single key, still needs a useful drag range.
        // Position, rotation and scale have unusually wide legal limits.
        switch property {
        case .clip(.rotation): return max(limits.lowerBound, low - 180)...min(limits.upperBound, high + 180)
        case .clip(.x), .clip(.y), .clip(.scale):
            let margin = max(1, abs(low) / 2)
            return max(limits.lowerBound, low - margin)...min(limits.upperBound, high + margin)
        default: return limits
        }
    }
}

struct GraphAxes {
    let range: TimeRange
    let rect: CGRect
    let low: Double
    let high: Double
    var span: Double { high - low }

    init(size: CGSize, range: TimeRange, bounds: ClosedRange<Double>) {
        self.range = range
        rect = CGRect(x: 24, y: 24, width: max(1, size.width - 48), height: max(1, size.height - 48))
        let margin = bounds.lowerBound == bounds.upperBound ? max(abs(bounds.lowerBound) * 0.25, 0.5) : 0
        low = bounds.lowerBound - margin
        high = bounds.upperBound + margin
    }

    /// At frame detail a slow curve can vary by less than 0.0001 in
    /// the entire window. Keep adjacent one-percent nudges distinguishable.
    func tick(_ value: Double) -> String {
        let magnitude = max(abs(low), abs(high))
        guard magnitude.isFinite, span.isFinite, span > 0, magnitude > 0 else { return Self.format(value) }
        let digits = Int(ceil(log10(magnitude) - log10(span))) + 3
        return value.formatted(.number.precision(.significantDigits(1...min(12, max(4, digits)))))
    }

    static func format(_ value: Double) -> String {
        value.formatted(.number.precision(.significantDigits(1...12)))
    }

    func x(_ time: Time) -> CGFloat {
        rect.minX + rect.width * CGFloat((time - range.start).flicks) / CGFloat(max(1, range.duration.flicks))
    }

    func point(_ time: Time, _ value: Double) -> CGPoint {
        CGPoint(x: x(time), y: rect.maxY - rect.height * CGFloat((value - low) / span))
    }

    func time(_ x: CGFloat) -> Time {
        range.start + range.duration.scaled(by: Double(min(max((x - rect.minX) / rect.width, 0), 1)))
    }

    func value(_ y: CGFloat) -> Double {
        low + span * Double((rect.maxY - min(max(y, 8), rect.maxY + 16)) / rect.height)
    }
}

/// One entry per open editor. Moving the selection, changing graph mode and
/// showing feedback don't change the curve. Edits, undo and zoom do.
final class KeyframeGraphCache {
    private struct Request: Equatable {
        let clip: Clip
        let range: TimeRange
        let rate: FrameRate
        let property: KeyframedProperty
    }
    private var previous: Request?
    private var graph: KeyframeGraph?

    func read(clip: Clip, range: TimeRange, rate: FrameRate, property: KeyframedProperty,
              sample: () -> KeyframeGraph?) -> KeyframeGraph? {
        let request = Request(clip: clip, range: range, rate: rate, property: property)
        if request == previous { return graph }
        guard var next = sample() else { return nil }
        next.keyframes = KeyframeGraphWindow.visible(next, clip: clip, rate: rate)
        previous = request
        graph = next
        return next
    }
}
