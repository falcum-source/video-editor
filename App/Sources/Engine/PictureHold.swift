import EditorCore

/// Source ranges stretched for a still and transition handles. A fixed
/// 1/60 second can contain two or four different high-speed pictures.
struct PictureHold: Sendable {
    var track: TimeRange?
    var minimum: Time?
    var nominal: Time?

    /// The shortest verified interval between different pictures, used
    /// only for playback telemetry. No inference from an average VFR rate,
    /// fractional repeats (e.g. 24 into 60) or a missing timing property.
    func uniqueFrame(for frame: Time) -> Time? {
        guard frame > .zero, let minimum, minimum == nominal, minimum > frame,
              minimum.flicks % frame.flicks == 0 else { return nil }
        return minimum
    }

    /// Never increase the previous maximum read, including on unknown files.
    var limit: Time {
        var duration = FrameRate.fps60.frame
        if let minimum, minimum > .zero { duration = min(duration, minimum) }
        if let nominal, nominal > .zero { duration = min(duration, nominal) }
        return duration
    }

    /// Regular tracks can start later than the asset. Only use their frame
    /// grid when the track's shortest and nominal durations agree. Preserve
    /// the requested timestamp on variable-rate captures.
    func source(at time: Time, within bounds: TimeRange) -> TimeRange? {
        let first = max(bounds.start, track?.start ?? bounds.start)
        let end = min(bounds.end, track?.end ?? bounds.end)
        guard first < end else { return nil }
        var at = max(first, time)
        if let track, let minimum, minimum > .zero, minimum == nominal {
            let offset = min(at, end - Time(flicks: 1)) - track.start
            let ticks = offset.flicks / minimum.flicks * minimum.flicks
            let start = track.start + Time(flicks: ticks)
            at = max(first, start)
            return TimeRange(start: at, duration: min(limit, end - at, minimum - (at - start)))
        }
        if at >= end { at = max(first, end - limit) }
        return TimeRange(start: at, duration: min(limit, end - at))
    }

    /// The importer retains audio running up to 1 ms past the picture.
    /// This can create one extra video tick, exactly at the exclusive
    /// picture out point. Stretch only the final visible project interval
    /// into that gap, preserving every earlier timestamp and all audio.
    /// Returns the interval *before* stretching, in timeline coordinates.
    func shortTail(_ clip: Clip, mediaLength: Time, frame: Time) -> TimeRange? {
        guard !clip.isRemapped, clip.speed == 1, frame > .zero, let track,
              track.end < mediaLength, mediaLength - track.end <= Time(seconds: 0.001),
              clip.sourceStart + clip.sourceDuration == mediaLength else { return nil }
        let end = clip.end - (mediaLength - track.end)
        guard end > .zero else { return nil }
        let start = Time(flicks: (end.flicks - 1) / frame.flicks * frame.flicks)
        guard start >= clip.start, clip.sourceStart + (start - clip.start) >= track.start,
              clip.end > start + frame else { return nil }
        return TimeRange(start: start, end: end)
    }

    /// Audio uses the same timeline pieces but omits every held interval.
    func pieces(_ clip: Clip, before: Time, after: Time, length: Time, step: Time) -> [RemapPiece] {
        var pieces = clip.remapPieces(before: before, after: after, mediaLength: length, step: step, holdFrame: limit)
        let bounds = TimeRange(start: .zero, duration: length)
        for i in pieces.indices where pieces[i].hold {
            let at = clip.freeze ? clip.sourceStart : (pieces[i].source.start == .zero ? .zero : length)
            guard let selected = source(at: at, within: bounds) else { return [] }
            pieces[i].source = selected
        }
        return pieces
    }
}
