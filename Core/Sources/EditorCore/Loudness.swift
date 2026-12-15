import Foundation

/// A clip's loudness over time, as points joined by straight lines (what an audio mix's volume ramps play): its
/// volume and volume keyframes, times its fade or transition in and out.
public struct LoudnessPoint: Hashable, Sendable {
    public var time: Time
    public var gain: Double
}

extension Clip {
    /// From the start of `rise` (or the clip's start) to the end of `fall` (or the clip's end). `rise` and `fall`
    /// are the transition windows into and out of the clip, when it has them; otherwise its fades are used. Eased
    /// keyframes are followed with a point every `step`.
    public func loudness(rise transitionIn: TimeRange? = nil, fall transitionOut: TimeRange? = nil,
                         step: Time = Time(seconds: 0.05)) -> [LoudnessPoint] {
        var rise = transitionIn ?? (fadeIn > .zero ? TimeRange(start: start, duration: fadeIn) : nil)
        var fall = transitionOut ?? (fadeOut > .zero ? TimeRange(start: end - fadeOut, duration: fadeOut) : nil)
        // A fall that starts before the rise is over starts where it ends.
        if let r = rise, let f = fall, f.start < r.end {
            fall = f.end > r.end ? TimeRange(start: r.end, end: f.end) : nil
            if r.duration <= .zero { rise = nil }
        }
        let first = rise?.start ?? start
        let last = fall?.end ?? end
        guard last > first else { return [] }

        func shape(_ t: Time) -> Double {
            var g = 1.0
            if let r = rise, r.duration > .zero, t < r.end {
                g *= min(max(Double((t - r.start).flicks) / Double(r.duration.flicks), 0), 1)
            }
            if let f = fall, f.duration > .zero, t > f.start {
                g *= min(max(Double((f.end - t).flicks) / Double(f.duration.flicks), 0), 1)
            }
            return g
        }

        var times: Set<Time> = [first, last]
        for r in [rise, fall].compactMap({ $0 }) { times.insert(r.start); times.insert(r.end) }
        let keys = keyframes.volume
        for (i, k) in keys.enumerated() {
            let at = start + (speed == 1 ? k.time - sourceStart : (k.time - sourceStart).scaled(by: 1 / speed))
            times.insert(at)
            // Between an eased keyframe and the next one, the curve isn't straight: follow it closely. A hold
            // jumps at the next keyframe: a point just before it keeps the jump short.
            guard i + 1 < keys.count else { continue }
            let next = start + (speed == 1 ? keys[i + 1].time - sourceStart : (keys[i + 1].time - sourceStart).scaled(by: 1 / speed))
            switch k.easing {
            case .linear: break
            case .easeInOut:
                var t = at + step
                while t < next { times.insert(t); t += step }
            case .hold:
                times.insert(next - Time(flicks: max(1, step.flicks / 10)))
            }
        }
        return times.filter { $0 >= first && $0 <= last }.sorted().map {
            LoudnessPoint(time: $0, gain: max(0, volume(at: $0)) * shape($0))
        }
    }
}
