import EditorCore

/// Read original-file positions in timeline order. The composition uses
/// straight pieces of the speed ramp, not the instantaneous curve. Locate
/// only the piece being read, even when scrolling into a multi-hour ramp.
struct PlaybackSourceClock {
    let window: TimeRange
    private let clip: Clip
    private let step: Int64
    private var key = 0
    private var piece = TimeRange(start: .zero, end: .zero)
    private var source = TimeRange(start: .zero, end: .zero)

    init(_ clip: Clip, rate: FrameRate, transitions: [TimeRange] = []) {
        self.clip = clip
        step = rate.frame.flicks * TimeRemapRenderer.stepFrames
        window = TimeRange(start: min(clip.start, transitions.map(\.start).min() ?? clip.start),
                           end: max(clip.end, transitions.map(\.end).max() ?? clip.end))
    }

    var straightUntil: Time { clip.speedRamp == nil || clip.freeze ? window.end : piece.end }

    mutating func sourceTime(at time: Time) -> Time {
        guard let keys = clip.speedRamp, !clip.freeze, window.contains(time) else {
            return clip.sourceTime(at: time)
        }
        if time < piece.start || time >= piece.end {
            if time < piece.start { key = 0 }
            while key < keys.count, clip.start + keys[key].time <= time { key += 1 }
            var a = key == 0 ? window.start : max(window.start, clip.start + keys[key - 1].time)
            var b = key == keys.count ? window.end : min(window.end, clip.start + keys[key].time)
            if key > 0, key < keys.count, keys[key - 1].easing != .hold, keys[key - 1].speed != keys[key].speed {
                // Clip.remapPieces divides the *whole* inter-key stretch into
                // equal pieces no longer than step, rounding each cut down.
                let length = (b - a).flicks
                let count = (length - 1) / step + 1
                let offset = (time - a).flicks
                func cut(_ i: Int64) -> Time {
                    // Avoid multiplying a long duration by the piece number.
                    a + Time(flicks: length / count * i + (length % count) * i / count)
                }
                var i = Int64(Double(offset) * Double(count) / Double(length))
                if cut(i + 1) <= time { i += 1 }
                b = cut(i + 1)
                a = cut(i)
            }
            piece = TimeRange(start: a, end: b)
            source = TimeRange(start: clip.sourceTime(at: a), end: clip.sourceTime(at: b))
        }
        let fraction = (time - piece.start).seconds / piece.duration.seconds
        return source.start + source.duration.scaled(by: fraction)
    }
}
