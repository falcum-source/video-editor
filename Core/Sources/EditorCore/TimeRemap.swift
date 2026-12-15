import Foundation

// Time remapping: speed ramps, reverse and freeze frames.
//
// A clip normally plays its media at one speed (`Clip.speed`). Three things change that:
// - `speedRamp`: the speed changes over the clip (a curve, like Premiere's time remapping or LumaFusion's speed
//   keyframes). Keys are at CLIP times (time since the clip's start on the timeline), each with a speed and how
//   the speed goes on to the next key. Before the first key the speed is the first key's, after the last the
//   last one's. While there is a ramp, `speed` is not used for playing; it is the speed the clip goes back to
//   when the ramp is cleared.
// - `reversed`: the media plays backwards. `sourceStart` is still the earliest moment of the media used (so
//   `sourceRange` is the piece used either way); the clip starts at the end of that piece.
// - `freeze`: the clip shows one frame of its media (at `sourceStart`) for its whole length, with no sound.
//
// "Playback offset" below is how far the clip has got through its piece of the media at a clip time:
// `sourceOffset(atClipTime:)`, the speed curve integrated from the clip's start (negative before it). Going
// forwards that is added to `sourceStart`; reversed it is taken off the end of the piece.
//
// Key times are clip times, so an edit that changes where a clip starts in time (a split, trimming its start) moves
// its keys along by the same amount: the curve stays on the same picture. Keys outside the clip are kept, as
// keyframes are: they still shape the curve inside it, and bring it back when the clip is trimmed out again.

// Ramp keys use the keyframes' `Easing` (Keyframes.swift), read for speed:
// - linear: a straight line to the next key's speed;
// - hold: this key's speed until the next key, then a jump;
// - easeIn, easeOut: slow to leave the key (u²), slow to reach the next (u(2 − u));
// - easeInOut: gentle at both keys (smoothstep, an S-curve as a Bézier with flat handles);
// - cubicBezier: the curve's y at x = u, with its handles' y kept inside 0…1 (`rampCurve`): a speed curve doesn't
//   overshoot, so the speed stays between its two keys'.
// The integral of each shape is closed-form (a custom curve's is a polynomial in the curve's parameter), so the
// media time of any moment is exact.
extension Easing {
    /// The shape between two ramp keys, 0…1 over the stretch, as a share of the change of speed.
    func rampShape(_ u: Double) -> Double {
        switch self {
        case .linear: return u
        case .hold: return 0
        case .easeIn: return u * u
        case .easeOut: return u * (2 - u)
        case .easeInOut: return u * u * (3 - 2 * u)
        case .cubicBezier: return rampCurve.y(atX: min(max(u, 0), 1))
        }
    }

    /// The integral of `rampShape` from 0 to u.
    func rampArea(_ u: Double) -> Double {
        switch self {
        case .linear: return u * u / 2
        case .hold: return 0
        case .easeIn: return u * u * u / 3
        case .easeOut: return u * u - u * u * u / 3
        case .easeInOut: return u * u * u - u * u * u * u / 2
        case .cubicBezier:
            return rampCurve.area(toX: min(max(u, 0), 1))
        }
    }

    /// A custom curve for speed: handles' x inside 0…1, y inside 0…1, so the curve (inside its handles' hull)
    /// never leaves 0…1.
    private var rampCurve: UnitBezier {
        let p = controlPoints?.clamped ?? EasingControlPoints(x1: 0, y1: 0, x2: 1, y2: 1)
        return UnitBezier(EasingControlPoints(x1: p.x1, y1: min(max(p.y1, 0), 1), x2: p.x2, y2: min(max(p.y2, 0), 1)))
    }
}

/// One point of a speed ramp.
public struct SpeedKey: Hashable, Codable, Sendable {
    /// Clip time: since the clip's start on the timeline.
    public var time: Time
    /// Times the media's own speed (Project.speedRange).
    public var speed: Double
    /// How the speed goes on to the next key.
    public var easing: Easing

    public init(time: Time, speed: Double, easing: Easing = .easeInOut) {
        self.time = time; self.speed = speed; self.easing = easing
    }
}

/// How a clip slowed down below its media's frame rate is drawn.
public enum SlowMotionQuality: String, Codable, CaseIterable, Sendable {
    /// Each frame of the media is shown for longer (frames repeat). Fastest; sharp but steppy.
    case frameSampling
    /// The two media frames around each moment are mixed by how near each one is: smoother movement, a little
    /// ghosting.
    case frameBlending
    /// The frames in between are made up by following the movement between the two media frames (optical flow).
    /// Smoothest; the slowest to draw.
    case opticalFlow

    public var title: String {
        switch self {
        case .frameSampling: return "Frame sampling"
        case .frameBlending: return "Frame blending"
        case .opticalFlow: return "Optical flow"
        }
    }
}

/// Ready-made speed ramps (`Project.applySpeedRampPreset`). Speeds are times the clip's own constant speed.
public enum SpeedRampPreset: String, Codable, CaseIterable, Sendable {
    /// 1× at the start, smoothly up to 3× at the end.
    case rampUp
    /// 3× at the start, smoothly down to 1× at the end.
    case rampDown
    /// 1×, up to 4× through the middle third or so, back to 1×.
    case speedUpMiddle
    /// Fast (2.5×), slowing to 0.25× around a moment (the hit), then fast again.
    case slowMoHit

    public var title: String {
        switch self {
        case .rampUp: return "Ramp up"
        case .rampDown: return "Ramp down"
        case .speedUpMiddle: return "Speed up middle"
        case .slowMoHit: return "Slow-mo hit"
        }
    }
}

/// A stretch of a clip that plays one piece of a file at one steady speed, for the engine: a speed ramp is made of
/// many short ones, since AVFoundation can only stretch a time range evenly.
public struct RemapPiece: Hashable, Sendable {
    /// Where it plays on the timeline.
    public var timeline: TimeRange
    /// The piece of the file it plays, stretched to `timeline`'s length. For a reversed clip it is in the reversed
    /// copy of the file (where time t is the original's `mediaLength - t`).
    public var source: TimeRange
    /// A still: `source` is one frame, shown for the whole stretch (a freeze frame, or a handle past the end of the
    /// media). Silent for sound.
    public var hold: Bool
    /// `source` is in the reversed copy of the file.
    public var reversedFile: Bool

    public init(timeline: TimeRange, source: TimeRange, hold: Bool, reversedFile: Bool) {
        self.timeline = timeline
        self.source = source
        self.hold = hold
        self.reversedFile = reversedFile
    }
}

extension Clip {
    /// Whether the clip's time runs other than at one steady speed forwards (a ramp, reversed or a freeze).
    public var isRemapped: Bool { speedRamp != nil || reversed || freeze }

    /// The ramp's keys, sorted. Empty without a ramp.
    var rampKeys: [SpeedKey] { speedRamp ?? [] }

    /// The speed at a clip time (time since the clip's start). 0 for a freeze frame.
    public func speed(atClipTime t: Time) -> Double {
        if freeze { return 0 }
        guard let keys = speedRamp, let first = keys.first, let last = keys.last else { return speed }
        if t <= first.time { return first.speed }
        if t >= last.time { return last.speed }
        let i = Clip.segment(keys, containing: Double(t.flicks))
        let a = keys[i], b = keys[i + 1]
        let u = Double((t - a.time).flicks) / Double((b.time - a.time).flicks)
        return a.speed + (b.speed - a.speed) * a.easing.rampShape(u)
    }

    /// The fastest and slowest speed the clip plays at inside itself.
    public var speedBounds: ClosedRange<Double> {
        if freeze { return 0...0 }
        guard let keys = speedRamp, !keys.isEmpty else { return speed...speed }
        // Every easing stays between its two keys' speeds, so the keys inside and the speeds at the edges bound it.
        var speeds = keys.filter { $0.time > .zero && $0.time < duration }.map(\.speed)
        speeds += [speed(atClipTime: .zero), speed(atClipTime: duration)]
        return speeds.min()!...speeds.max()!
    }

    /// The speed keyframe tolerances count with (`Clip.keyframeTolerance`): the fastest the clip plays, so that a
    /// keyframe is still found from the nearest frame where its picture is shown.
    var keyframeSpeed: Double { speedRamp == nil ? speed : speedBounds.upperBound }

    /// How far into its piece of the media the clip has played at a clip time: the speed curve integrated from the
    /// clip's start (negative before it). 0 for a freeze frame.
    public func sourceOffset(atClipTime t: Time) -> Time {
        if freeze { return .zero }
        guard speedRamp != nil else { return t.scaled(by: speed) }
        return Time(flicks: Int64((rampIntegral(Double(t.flicks)) - rampIntegral(0)).rounded()))
    }

    /// The clip time at which a playback offset is reached: the inverse of `sourceOffset(atClipTime:)`. Zero for a
    /// freeze frame.
    public func clipTime(atSourceOffset offset: Time) -> Time {
        if freeze { return .zero }
        guard speedRamp != nil else { return offset.scaled(by: 1 / speed) }
        return Time(flicks: Int64(rampInverse(Double(offset.flicks) + rampIntegral(0)).rounded()))
    }

    /// How long on the timeline a length of the media lasts when played from the clip's start (with the clip's
    /// speed or ramp).
    public func timelineDuration(forSource length: Time) -> Time { clipTime(atSourceOffset: length) }

    /// The media's time shown at a timeline time (inside the clip, or past its edges for transitions).
    public func remappedSourceTime(at time: Time) -> Time {
        if freeze { return sourceStart }
        let offset = sourceOffset(atClipTime: time - start)
        if reversed { return sourceStart + sourceOffset(atClipTime: duration) - offset }
        return sourceStart + offset
    }

    /// The timeline time at which the clip shows a moment of its media (for keyframes, which are in media time).
    /// The clip's start for a freeze frame.
    public func timelineTime(atSource source: Time) -> Time {
        if freeze { return start }
        if speedRamp == nil, !reversed {
            return start + (speed == 1 ? source - sourceStart : (source - sourceStart).scaled(by: 1 / speed))
        }
        let offset = reversed ? sourceStart + sourceOffset(atClipTime: duration) - source : source - sourceStart
        return start + clipTime(atSourceOffset: offset)
    }

    /// Whether two clips play their media the same way (for linked picture and sound, which must stay in sync).
    func playsSameTime(as other: Clip) -> Bool {
        sourceStart == other.sourceStart && speed == other.speed && speedRamp == other.speedRamp
            && reversed == other.reversed && freeze == other.freeze
    }

    /// Makes the clip play only the part [a, b] of its own clip time (a may be negative and b past its end, to make
    /// it longer): where it starts in its media, and its keys moved so the curve stays on the same picture. Call
    /// before changing `start` and `duration` (the caller sets those).
    mutating func rewindow(from a: Time, to b: Time) {
        if freeze { return }
        if reversed {
            // The latest moment used is shown first; the earliest (sourceStart) last, at b.
            sourceStart = max(.zero, sourceStart + sourceOffset(atClipTime: duration) - sourceOffset(atClipTime: b))
        } else if speedRamp == nil {
            sourceStart = max(.zero, sourceStart + a.scaled(by: speed))
        } else {
            sourceStart = max(.zero, sourceStart + sourceOffset(atClipTime: a))
        }
        if a != .zero, var keys = speedRamp {
            for i in keys.indices { keys[i].time -= a }
            speedRamp = keys
        }
    }

    // MARK: The curve's integral

    /// Index of the key starting the stretch that holds t (between the first and last key).
    static func segment(_ keys: [SpeedKey], containing t: Double) -> Int {
        var low = 0, high = keys.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if Double(keys[mid].time.flicks) <= t { low = mid } else { high = mid }
        }
        return low
    }

    /// The ramp's integral from its first key to t (in flicks; negative before the first key).
    func rampIntegral(_ t: Double) -> Double {
        let keys = rampKeys
        guard let first = keys.first else { return t * speed }
        let t0 = Double(first.time.flicks)
        if t <= t0 || keys.count == 1 { return (t - t0) * first.speed }
        var sum = 0.0
        for i in 0..<(keys.count - 1) {
            let a = keys[i], b = keys[i + 1]
            let ta = Double(a.time.flicks), tb = Double(b.time.flicks)
            let length = tb - ta
            if t <= tb {
                let u = (t - ta) / length
                return sum + length * (a.speed * u + (b.speed - a.speed) * a.easing.rampArea(u))
            }
            sum += length * (a.speed + (b.speed - a.speed) * a.easing.rampArea(1))
        }
        return sum + (t - Double(keys[keys.count - 1].time.flicks)) * keys[keys.count - 1].speed
    }

    /// The time t at which `rampIntegral(t)` reaches a value.
    func rampInverse(_ value: Double) -> Double {
        let keys = rampKeys
        guard let first = keys.first else { return value / speed }
        let t0 = Double(first.time.flicks)
        if value <= 0 || keys.count == 1 { return t0 + value / first.speed }
        var sum = 0.0
        for i in 0..<(keys.count - 1) {
            let a = keys[i], b = keys[i + 1]
            let ta = Double(a.time.flicks), length = Double(b.time.flicks) - ta
            let area = length * (a.speed + (b.speed - a.speed) * a.easing.rampArea(1))
            if value <= sum + area {
                // The integral rises steadily (every speed is above zero): halve the stretch until it is found.
                let want = value - sum
                var low = 0.0, high = 1.0
                for _ in 0..<64 {
                    let mid = (low + high) / 2
                    let got = length * (a.speed * mid + (b.speed - a.speed) * a.easing.rampArea(mid))
                    if got < want { low = mid } else { high = mid }
                }
                return ta + length * (low + high) / 2
            }
            sum += area
        }
        let last = keys[keys.count - 1]
        return Double(last.time.flicks) + (value - sum) / last.speed
    }

    /// Mean speed over a stretch between two keys (its integral over its length).
    static func meanSpeed(_ a: Double, _ b: Double, _ easing: Easing) -> Double { a + (b - a) * easing.rampArea(1) }

    /// Keys made from points on the media (playback offsets from the clip's start) with their speeds: each key is
    /// put at the clip time where the curve the keys make reaches its point. Points sorted, strictly increasing.
    static func keys(anchoredAt points: [(offset: Time, speed: Double, easing: Easing)]) -> [SpeedKey] {
        guard let first = points.first else { return [] }
        var t = Double(first.offset.flicks) / first.speed   // the first key's speed holds before it
        var out = [SpeedKey(time: Time(flicks: Int64(t.rounded())), speed: first.speed, easing: first.easing)]
        for (a, b) in zip(points, points.dropFirst()) {
            t += Double((b.offset - a.offset).flicks) / meanSpeed(a.speed, b.speed, a.easing)
            out.append(SpeedKey(time: Time(flicks: Int64(t.rounded())), speed: b.speed, easing: b.easing))
        }
        return out
    }

    /// For smooth slow motion: how far the clip is at a timeline time from the media frame on screen towards the
    /// next one played (0…1), or nil where frames aren't mixed (frame sampling, a freeze frame, or 1× or faster
    /// there). Frames are taken as `mediaFrame` apart from the file's start; a reversed clip counts in the
    /// reversed copy (`mediaLength - time`), whose next frame is the original's previous one.
    public func slowMotionMix(at time: Time, mediaFrame: Time, mediaLength: Time) -> Double? {
        guard slowMotionQuality != .frameSampling, !freeze, mediaFrame > .zero,
              speed(atClipTime: time - start) < 1 else { return nil }
        let shown = sourceTime(at: time)
        let file = reversed ? mediaLength - shown : shown
        let f = Double(file.flicks) / Double(mediaFrame.flicks)
        return min(max(f - f.rounded(.down), 0), 1)
    }

    // MARK: Pieces for the engine

    /// The clip as stretches of a file, each at one steady speed, over its own length plus `before` and `after`
    /// (the extra it plays for transitions). A ramp is cut into stretches of at most `step` while its speed changes
    /// (steady stretches stay whole). Where the media has no more, its first or last frame is held (`hold`; one
    /// `holdFrame` long in the file). A reversed clip's pieces are in the reversed copy of the file.
    public func remapPieces(before: Time = .zero, after: Time = .zero, mediaLength: Time, step: Time,
                            holdFrame: Time) -> [RemapPiece] {
        let window = TimeRange(start: start - before, end: end + after)
        guard window.duration > .zero, mediaLength > .zero else { return [] }
        let hf = min(holdFrame, mediaLength)
        if freeze {
            let at = min(max(.zero, sourceStart), mediaLength - hf)
            return [RemapPiece(timeline: window, source: TimeRange(start: at, duration: hf), hold: true, reversedFile: false)]
        }
        // Where in the file played the clip is at clip time t: base + sourceOffset(t), always rising.
        let base = reversed ? mediaLength - sourceStart - sourceOffset(atClipTime: duration) : sourceStart
        func place(_ t: Time) -> Time { base + sourceOffset(atClipTime: t) }
        // The clip times where the file starts and ends.
        let fileStart = start + clipTime(atSourceOffset: .zero - base)
        let fileEnd = start + clipTime(atSourceOffset: mediaLength - base)

        // Cut points: the window's edges, the file's, the ramp's keys and steps between them.
        var cuts: Set<Time> = [window.start, window.end]
        for t in [fileStart, fileEnd] where t > window.start && t < window.end { cuts.insert(t) }
        let keys = rampKeys
        if !keys.isEmpty, step > .zero {
            for k in keys where start + k.time > window.start && start + k.time < window.end { cuts.insert(start + k.time) }
            for (a, b) in zip(keys, keys.dropFirst()) where a.speed != b.speed {
                let low = max(start + a.time, window.start), high = min(start + b.time, window.end)
                guard low < high else { continue }
                let n = Int64((Double((high - low).flicks) / Double(step.flicks)).rounded(.up))
                if n > 1 { for i in 1..<n { cuts.insert(low + Time(flicks: (high - low).flicks * i / n)) } }
            }
        }
        let sorted = cuts.sorted()
        var out: [RemapPiece] = []
        for (a, b) in zip(sorted, sorted.dropFirst()) where b > a {
            let mid = Time(flicks: (a.flicks + b.flicks) / 2)
            let range = TimeRange(start: a, end: b)
            if mid < fileStart || mid >= fileEnd {
                let at = mid < fileStart ? Time.zero : mediaLength - hf
                let piece = RemapPiece(timeline: range, source: TimeRange(start: at, duration: hf), hold: true,
                                       reversedFile: reversed)
                // Holds next to each other are one.
                if let last = out.last, last.hold, last.source == piece.source, last.timeline.end == a {
                    out[out.count - 1].timeline.duration += range.duration
                } else {
                    out.append(piece)
                }
                continue
            }
            let from = min(max(.zero, place(a - start)), mediaLength)
            let to = min(max(from, place(b - start)), mediaLength)
            guard to > from else { continue }
            out.append(RemapPiece(timeline: range, source: TimeRange(start: from, end: to), hold: false, reversedFile: reversed))
        }
        return out
    }
}

extension Project {
    /// How many whole frames of timeline the clip can last from where it starts now, before its media runs out
    /// (going forwards: from sourceStart to the end of the media; reversed: from the latest moment it shows back
    /// to the media's start).
    func framesAvailable(_ clip: Clip, mediaLength: Time) -> Int64 {
        if !clip.isRemapped { return frames(in: mediaLength - clip.sourceStart, speed: clip.speed) }
        if clip.freeze { return Int64.max / 4 }
        let room = clip.reversed ? clip.sourceStart + clip.sourceDuration : mediaLength - clip.sourceStart
        return wholeFrames(clip.clipTime(atSourceOffset: room + Time(flicks: 64)))
    }

    /// How many whole frames the clip can last with its piece of the media starting at `sourceStart` (either
    /// way round), before its media runs out.
    func framesFromSourceStart(_ clip: Clip, mediaLength: Time) -> Int64 {
        if !clip.isRemapped { return frames(in: mediaLength - clip.sourceStart, speed: clip.speed) }
        if clip.freeze { return Int64.max / 4 }
        return wholeFrames(clip.clipTime(atSourceOffset: mediaLength - clip.sourceStart + Time(flicks: 64)))
    }

    /// How many whole frames the clip's start can move earlier before its media runs out.
    func framesBefore(_ clip: Clip, mediaLength: Time) -> Int64 {
        if !clip.isRemapped { return frames(in: clip.sourceStart, speed: clip.speed) }
        if clip.freeze { return Int64.max / 4 }
        let room = clip.reversed ? mediaLength - clip.sourceStart - clip.sourceDuration : clip.sourceStart
        return wholeFrames(.zero - clip.clipTime(atSourceOffset: .zero - room - Time(flicks: 64)))
    }

    private func wholeFrames(_ t: Time) -> Int64 {
        max(0, Int64((Double(t.flicks) / Double(frame.flicks)).rounded(.down)))
    }

    /// The clip's group, with the media length of each clip that plays a piece of a file (nil for pictures,
    /// titles and freeze frames, whose timing these edits leave alone).
    private func timedGroup(_ clipID: UUID) throws -> [(at: (track: Int, clip: Int), length: Time?)] {
        try unlockedGroup(clipID).map { at in
            let clip = tracks[at.track].clips[at.clip]
            return (at, clip.freeze ? nil : sourceLength(of: clip))
        }
    }

    /// Changes how a clip group plays its media (`change`, on each clip that plays a piece of a file), keeping the
    /// same piece of the media: the length follows. Linked clips keep one length (the shortest any of them can
    /// have). Later clips make room when it gets longer.
    private mutating func retime(_ clipID: UUID, _ change: (inout Clip) throws -> Void) throws -> Clip {
        let group = try timedGroup(clipID)
        var changed: [Clip?] = []
        for (at, length) in group {
            var clip = tracks[at.track].clips[at.clip]
            guard let length else { changed.append(nil); continue }
            let source = clip.sourceDuration
            try change(&clip)
            let wanted = settings.frameRate.snap(clip.timelineDuration(forSource: source))
            let fits = Time(flicks: min(framesFromSourceStart(clip, mediaLength: length), Int64.max / 4 / frame.flicks) * frame.flicks)
            if fits < frame {
                // Not even a frame of the media left at this speed.
                guard !clip.isRemapped else { throw EditError.outOfRange }
            }
            clip.duration = max(frame, min(wanted, fits))
            if !clip.isRemapped, clip.sourceDuration > length - clip.sourceStart + Time(flicks: 64) {
                // One frame at this speed is more than the media has left: a touch slower (as setSpeed).
                clip.speed = max(Project.speedRange.lowerBound, Double((length - clip.sourceStart).flicks) / Double(clip.duration.flicks))
            }
            changed.append(clip)
        }
        guard let duration = changed.compactMap({ $0?.duration }).min() else {
            return tracks[group[0].at.track].clips[group[0].at.clip]
        }
        let oldEnd = tracks[group[0].at.track].clips[group[0].at.clip].end
        return try transact { p in
            var overlap = Time.zero
            for (i, (at, _)) in group.enumerated() {
                var clip = changed[i] ?? p.tracks[at.track].clips[at.clip]
                if clip.duration != duration {
                    // A reversed clip that plays less of its piece still ends on the piece's first moment.
                    clip.rewindow(from: .zero, to: duration)
                    clip.duration = duration
                }
                p.clampFades(&clip)
                p.tracks[at.track].clips[at.clip] = clip
                if at.clip + 1 < p.tracks[at.track].clips.count {
                    overlap = max(overlap, clip.end - p.tracks[at.track].clips[at.clip + 1].start)
                }
            }
            if overlap > .zero { try p.rippleShift(tracks: Set(group.map(\.at.track)), from: oldEnd, by: overlap) }
            return p.tracks[group[0].at.track].clips[group[0].at.clip]
        }
    }

    // MARK: Speed ramps

    /// Gives a clip (and the clips linked to it, so picture and sound stay in sync) a speed ramp. Key times are
    /// read on the clip as it plays now (the graph under the clip as the user sees it): each key stays on the
    /// picture it was put on, at its new speed. The clip keeps the same piece of its media, so its length changes;
    /// later clips make room. Speeds are kept inside `speedRange`; keys less than half a frame apart count as one
    /// (the later one wins). No keys clears the ramp. Pictures, titles and freeze frames are left as they are.
    @discardableResult
    public mutating func setSpeedRamp(_ clipID: UUID, _ keys: [SpeedKey]) throws -> Clip {
        guard keys.allSatisfy({ $0.speed.isFinite }) else { throw EditError.outOfRange }
        guard !keys.isEmpty else { return try clearSpeedRamp(clipID) }
        var cleaned: [SpeedKey] = []
        for key in keys.sorted(by: { $0.time < $1.time }) {
            var key = key
            key.speed = min(max(key.speed, Project.speedRange.lowerBound), Project.speedRange.upperBound)
            key.easing = key.easing.normalized
            if let last = cleaned.last, (key.time - last.time).flicks * 2 < frame.flicks {
                cleaned[cleaned.count - 1] = key
            } else {
                cleaned.append(key)
            }
        }
        return try retime(clipID) { clip in
            // Each key on the picture the clip shows at its time now.
            let points = cleaned.map { (clip.sourceOffset(atClipTime: $0.time), $0.speed, $0.easing) }
            clip.speedRamp = Clip.keys(anchoredAt: points)
        }
    }

    /// Back to one steady speed (`Clip.speed`, the speed it had before the ramp), keeping the same piece of the
    /// media.
    @discardableResult
    public mutating func clearSpeedRamp(_ clipID: UUID) throws -> Clip {
        try retime(clipID) { $0.speedRamp = nil }
    }

    /// A ready-made ramp (see `SpeedRampPreset`), relative to the clip's steady speed. `at` is the timeline time of
    /// the moment the slow-mo hit slows down for (the playhead; the clip's middle when nil or outside the clip).
    /// Replaces any ramp the clip has. Keeps the same piece of the media, as `setSpeedRamp`.
    @discardableResult
    public mutating func applySpeedRampPreset(_ preset: SpeedRampPreset, to clipID: UUID, at time: Time? = nil) throws -> Clip {
        guard let clip = self.clip(clipID) else { throw EditError.noSuchClip }
        let base = clip.speed
        func v(_ x: Double) -> Double { min(max(base * x, Project.speedRange.lowerBound), Project.speedRange.upperBound) }
        let total = clip.sourceDuration
        func share(_ x: Double) -> Time { total.scaled(by: x) }
        let points: [(offset: Time, speed: Double, easing: Easing)]
        switch preset {
        case .rampUp: points = [(.zero, v(1), .easeInOut), (total, v(3), .easeInOut)]
        case .rampDown: points = [(.zero, v(3), .easeInOut), (total, v(1), .easeInOut)]
        case .speedUpMiddle:
            points = [(.zero, v(1), .easeInOut), (share(0.3), v(4), .linear), (share(0.7), v(4), .easeInOut), (total, v(1), .easeInOut)]
        case .slowMoHit:
            let inside = time.map { $0 > clip.start && $0 < clip.end } ?? false
            let hit = inside ? clip.sourceOffset(atClipTime: settings.frameRate.snap(time!) - clip.start) : share(0.5)
            // Media seconds: about half a second of easing each way, a quarter second of media (a second of
            // timeline at 0.25×) slow around the hit. Keys may fall outside the clip: they still shape the curve.
            let ease = Time(seconds: 0.6 * base), slow = Time(seconds: 0.125 * base)
            points = [(hit - slow - ease, v(2.5), .easeInOut), (hit - slow, v(0.25), .linear),
                      (hit + slow, v(0.25), .easeInOut), (hit + slow + ease, v(2.5), .easeInOut)]
        }
        return try retime(clipID) { clip in
            clip.speedRamp = Clip.keys(anchoredAt: points)
        }
    }

    // MARK: Reverse

    /// Plays a clip (and its linked clips: the sound runs backwards too) backwards, or forwards again. Same place,
    /// length and piece of the media. Pictures, titles and freeze frames are left as they are.
    @discardableResult
    public mutating func setReversed(_ clipID: UUID, _ on: Bool) throws -> Clip {
        let group = try timedGroup(clipID)
        for (at, length) in group where length != nil { tracks[at.track].clips[at.clip].reversed = on }
        return tracks[group[0].at.track].clips[group[0].at.clip]
    }

    // MARK: Slow motion

    /// How a clip is drawn where it plays slower than its media's frame rate. Only the picture; its linked sound
    /// clip is left alone.
    public mutating func setSlowMotionQuality(_ clipID: UUID, _ quality: SlowMotionQuality) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard tracks[at.track].kind == .video else { throw EditError.wrongTrackKind }
        tracks[at.track].clips[at.clip].slowMotionQuality = quality
    }

    // MARK: Freeze frame

    /// Holds the frame at a timeline time for `duration`: the video clip there (`clipID`, else the clip on the
    /// highest video track that isn't locked) is cut at that time and a still of that frame put in between; what
    /// comes after moves later on its track, and so does what is linked to it (the clip's sound gets a silent gap
    /// there). The still is a clip of its own (`Clip.freeze`): same look, effects and position as the clip, no
    /// sound, not linked. Gives the still.
    @discardableResult
    public mutating func freezeFrame(at time: Time, duration: Time, in clipID: UUID? = nil) throws -> Clip {
        let cut = settings.frameRate.snap(time)
        let length = max(frame, settings.frameRate.snap(duration))
        var target: UUID? = clipID
        if target == nil {
            for track in tracks.reversed() where track.kind == .video && !track.locked && !track.hidden {
                if let clip = track.clip(at: cut), mediaItem(clip.mediaID)?.kind == .video, !clip.freeze {
                    target = clip.id
                    break
                }
            }
        }
        guard let id = target else { throw EditError.noSuchClip }
        let at = try located(id)
        guard tracks[at.track].kind == .video else { throw EditError.wrongTrackKind }
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        let clip = tracks[at.track].clips[at.clip]
        guard let item = mediaItem(clip.mediaID), item.kind == .video, !clip.freeze else { throw EditError.wrongTrackKind }
        guard cut >= clip.start, cut < clip.end else { throw EditError.outOfRange }
        let mediaFrame = min(item.frameRate?.frame ?? frame, item.duration)
        // The frame on screen at the cut. Reversed, the time shown is the end of the frame on screen.
        var shown = clip.sourceTime(at: cut)
        if clip.reversed { shown -= mediaFrame }
        shown = min(max(.zero, shown), max(.zero, item.duration - mediaFrame))

        return try transact { p in
            if cut > clip.start { _ = try p.split(id, at: cut) }
            var still = clip
            still.id = UUID()
            still.renewEffectIDs()
            still.start = cut
            still.duration = length
            still.sourceStart = shown
            still.speed = 1
            still.speedRamp = nil
            still.reversed = false
            still.freeze = true
            still.muted = true
            still.audioEffects = []
            still.fadeIn = .zero
            still.fadeOut = .zero
            still.transitionIn = nil
            still.linkID = nil
            let t = try p.trackIndex(p.tracks[at.track].id)
            // Room is made from the cut on, on this track and on the tracks of what is linked to what moves.
            try p.rippleShift(tracks: [t], from: cut, by: length)
            p.tracks[t].clips.append(still)
            p.tracks[t].clips.sort { $0.start < $1.start }
            return still
        }
    }

    // MARK: Checking

    func remapProblems(_ clip: Clip, mediaLength: Time?) -> [String] {
        var out: [String] = []
        if let keys = clip.speedRamp {
            if keys.isEmpty { out.append("an empty speed ramp") }
            if zip(keys, keys.dropFirst()).contains(where: { $0.time >= $1.time }) { out.append("speed ramp keys out of order") }
            if keys.contains(where: { !$0.speed.isFinite || !Project.speedRange.contains($0.speed) }) {
                out.append("speed ramp key outside the speed range")
            }
        }
        if clip.freeze {
            if clip.speedRamp != nil || clip.reversed { out.append("a freeze frame with a ramp or reversed") }
            if clip.linkID != nil { out.append("a linked freeze frame") }
            if let mediaLength, clip.sourceStart >= mediaLength { out.append("a freeze frame past its media") }
        }
        return out
    }
}
