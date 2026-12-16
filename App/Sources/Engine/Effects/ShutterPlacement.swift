import EditorCore

/// One output frame can need a path at 19 different shutter positions.
/// Core evaluates a segment from its two endpoints and their stored handles.
/// Restrict long paths to the segments touched by this shutter, while leaving
/// all interpolation, timing, clamping and source mapping to Core.
struct ShutterPlacement {
    private let clip: Clip
    private let window: (clip: Clip, range: ClosedRange<Time>)?

    init(_ clip: Clip, from start: Time, to end: Time) {
        self.clip = clip
        let keys = clip.keyframes
        guard keys.motionPath != nil, keys.x.count >= 16, keys.x.count == keys.y.count else {
            window = nil
            return
        }
        let a = clip.sourceTime(at: start), b = clip.sourceTime(at: end)
        let times = min(a, b)...max(a, b)
        guard let indices = Self.keyRange(keys, covering: times) else {
            window = nil
            return
        }
        var sample = clip
        sample.keyframes.x = Array(keys.x[indices])
        sample.keyframes.y = Array(keys.y[indices])
        window = (sample, times)
    }

    static func keyRange(_ keys: ClipKeyframes, covering times: ClosedRange<Time>) -> ClosedRange<Int>? {
        guard keys.x.count >= 2, keys.x.count == keys.y.count else { return nil }
        var first = 0, last = keys.x.count - 1
        for i in keys.x.indices {
            let time = keys.x[i].time
            // Unpaired times disable motion paths in Core. Never turn
            // one back on by dropping mismatched points outside this frame.
            guard time == keys.y[i].time, i == 0 || time > keys.x[i - 1].time else {
                return nil
            }
            if time < times.lowerBound { first = i }
            if time > times.upperBound { last = min(last, i) }
        }
        first = min(first, keys.x.count - 2)
        last = max(last, first + 1)
        return first...last
    }

    func transform(at time: Time) -> ClipTransform {
        guard window != nil || clip.speedRamp != nil else { return clip.transform(at: time) }
        // Integrate a speed ramp only once per sample, not once per axis.
        // Check every sample, even on a malformed, non-monotone ramp.
        let source = clip.sourceTime(at: time)
        var sample = clip
        if let window, window.range.contains(source) { sample = window.clip }
        sample.sourceStart = source
        sample.freeze = true
        return sample.transform(at: time)
    }
}
