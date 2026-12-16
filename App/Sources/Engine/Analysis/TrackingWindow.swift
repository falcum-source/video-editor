import EditorCore

/// The selected box belongs to the frame on screen. Reverse playback
/// displays the last sample *before* a source boundary. Mask keys still
/// belong at the exact source clock, just as in the compositor.
struct TrackingWindow {
    let range: TimeRange
    let source: Time
    let picture: Time
    let reversed: Bool

    init?(clip: Clip, at time: Time) {
        let range = clip.freeze ? TimeRange(start: clip.sourceStart, duration: Time(flicks: 1)) : clip.sourceRange
        guard !range.isEmpty else { return nil }
        reversed = clip.reversed
        let source = clip.sourceTime(at: time).clamped(range.start, range.end)
        self.range = range
        self.source = source
        let tick = Time(flicks: 1)
        picture = (clip.reversed ? source - tick : source).clamped(range.start, range.end - tick)
    }

    /// Adjacent reads may include a sample that overlaps their first
    /// timestamp. Both trackers must skip it after priming at the anchor.
    func sweep(from anchor: Time, backwards: Bool) -> TimeRange {
        if backwards { return TimeRange(start: range.start, end: anchor.clamped(range.start, range.end)) }
        return TimeRange(start: source, end: range.end)
    }

    /// ReverseProxy presents the frame at the end of its original interval.
    /// Place its key at that boundary too, including variable-rate recordings.
    func sampleTime(_ timestamp: Time, duration: Time, anchor: Time, backwards: Bool) -> Time? {
        guard range.contains(timestamp), timestamp != anchor else { return nil }
        let time = reversed ? timestamp + min(max(duration, Time(flicks: 1)), range.end - timestamp) : timestamp
        if backwards { return timestamp < anchor && time < source ? time : nil }
        return timestamp > anchor && time > source ? time : nil
    }
}

extension Mask {
    /// An inverted zero-opacity hole still covers the entire picture.
    /// Never treat an almost-transparent frame as fully transparent.
    func needsRedaction(at time: Time) -> Bool {
        mode != .cut && (inverted || value(.opacity, at: time) != 0)
    }
}
