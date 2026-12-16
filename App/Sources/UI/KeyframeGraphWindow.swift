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

    static func offset(from key: Time, to target: Time, in window: TimeRange, rate: FrameRate) -> Time {
        rate.snap(target - key).clamped(rate.ceil(window.start - key), rate.floor(window.end - key))
    }

    /// Core returns the full source list for navigation. Exclude the keys
    /// outside a trim even if a freeze maps them all to the same timeline time.
    static func visible(_ graph: KeyframeGraph, clip: Clip) -> [KeyframeGraphKey] {
        let source = clip.sourceRange
        let keys = graph.keyframes.filter {
            (source.start...source.end).contains($0.sourceTime) && (clip.start...clip.end).contains($0.time)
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

    static func format(_ value: Double) -> String {
        value.formatted(.number.precision(.significantDigits(1...4)))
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
