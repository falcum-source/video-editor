import EditorCore

/// Interior tiles share a sample and allow a nearby keyframe. Near a cut
/// even the generator's tolerance must stay inside the material being used.
struct ThumbnailSample: Equatable {
    static let step = Time(flicks: Time.perSecond / 2)
    let time: Time
    let exact: Bool

    init(_ source: Time, exact: Bool) {
        let valid = max(.zero, source)
        self.exact = exact
        time = exact ? valid : Time(flicks: valid.flicks / Self.step.flicks * Self.step.flicks)
    }

    static func tile(at source: Time, in range: TimeRange, reversed: Bool) -> Self {
        let tick = Time(flicks: 1)
        // Freezes consume no source duration. One picture covers the whole clip.
        guard !range.isEmpty else { return Self(range.start, exact: true) }
        let last = range.end - tick
        let at = (reversed ? source - tick : source).clamped(range.start, last)
        let bin = Self(at, exact: false)
        if (range.start == .zero || bin.time - step >= range.start) && bin.time + step < range.end { return bin }
        // Keep one request per boundary bin, even at maximum zoom. Start
        // at the visible end of the bin in the direction of playback.
        let edge = reversed ? min(last, bin.time + step - tick) : max(range.start, bin.time)
        return Self(edge, exact: true)
    }

    static func endpoint(of clip: Clip, at timelineTime: Time, duration: Time) -> Time {
        let source = clip.sourceTime(at: timelineTime.clamped(clip.start, clip.end))
        let tick = Time(flicks: 1)
        let frame = clip.reversed && !clip.freeze ? max(clip.sourceStart, source - tick) : source
        return max(.zero, min(duration - tick, frame))
    }
}

/// Slip edits can move faster than the decoder. Keep at most one request
/// in flight per endpoint and skip every superseded position.
struct SlipFrameRequests {
    private(set) var latest: Time?
    private var decoding: Time?

    mutating func request(_ time: Time) -> Time? {
        guard time != latest else { return nil }
        latest = time
        if decoding != nil { return nil }
        decoding = time
        return time
    }

    mutating func finished() -> Time? {
        decoding = decoding == latest ? nil : latest
        return decoding
    }
}
