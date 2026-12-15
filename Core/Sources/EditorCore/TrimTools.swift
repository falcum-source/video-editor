import Foundation

// Pro trim tools (as in Premiere): roll, slip, slide and ripple trims, and the edit points the playhead jumps
// between. Like every edit they act on whole link groups (a clip and the clips linked to it change together), refuse
// clips on locked tracks (`trackLocked`), keep clips inside their media and land on frames.
//
// Each tool is asked for a change of so many frames. When the whole change can't be done it does as much of it as
// there is room for (a drag stops at the limit); when not even one frame can be done it throws `EditError.noRoom`
// and nothing changes.
//
// Rules worth knowing:
// - Roll: the cut between a clip and the clip touching it on the right moves; the left clip's group gets longer or
//   shorter at its end, the right clip's group at its start. Nothing else moves.
// - Slip: the clip plays an earlier or later part of its media; its place and length stay.
// - Slide: the clip (with its group) moves; the clips touching it on either side (with their groups) are trimmed so
//   no gap opens and nothing overlaps. Its media part stays.
// - Ripple trim: the edge moves and everything after it on the clip's tracks (and the tracks of linked clips
//   there, like Premiere's sync lock) moves along. The clip's start stays where it is for a start trim.
// - Ripple delete is `remove(_:ripple: true)` (Edits.swift).
// - Keyframes are kept in source time, so they stay on their picture.

/// Which way to look for the next edit point.
public enum EditDirection: Sendable, CaseIterable { case next, previous }

extension Project {
    // MARK: Helpers

    /// The tracks are sound after a trim: in order, not overlapping, from zero on, every clip at least a frame long
    /// and inside its media.
    func trimmedTracksAreSound(_ ts: Set<Int>) -> Bool {
        let slack = Time(flicks: 128)
        for t in ts where tracks.indices.contains(t) {
            var cursor = Time.zero
            for clip in tracks[t].clips {
                if clip.start < cursor || clip.duration < frame || clip.sourceStart < .zero { return false }
                if let length = sourceLength(of: clip), clip.sourceStart + clip.sourceDuration > length + slack {
                    return false
                }
                cursor = clip.end
            }
        }
        return true
    }

    /// Whole frames from one time on the grid to another.
    func framesBetween(_ from: Time, _ to: Time) -> Int64 {
        let f = frame.flicks
        return Int64((Double((to - from).flicks) / Double(f)).rounded())
    }

    /// A clip with its left edge moved by `delta` (later when positive), its right edge staying: its media start
    /// moves along. Moving past the start of the media leaves a negative source start, which the check refuses.
    mutating func headTrimmed(_ clip: Clip, by delta: Time) -> Clip {
        var clip = clip
        if sourceLength(of: clip) != nil {
            let raw = clip.sourceStart + delta.scaled(by: clip.speed)
            // A sliver of slack for rounding to whole flicks.
            clip.sourceStart = raw >= Time(flicks: -64) ? max(.zero, raw) : raw
        }
        clip.start += delta
        clip.duration -= delta
        if clip.duration > .zero { clampFades(&clip) }
        return clip
    }

    /// Does `apply` for `asked` frames, or for as many frames toward it as can be done (the trims here can always
    /// do less of what they can do). `apply` changes the project for a time and gives the tracks to check.
    /// Throws `noRoom` when not even one frame can be done, or the edit's own error (a locked track…).
    mutating func trimByFrames(_ asked: Int64, _ apply: (inout Project, Time) throws -> Set<Int>) throws {
        guard asked != 0 else { return }
        func attempt(_ k: Int64) -> Result<Project, Error> {
            var copy = self
            do {
                let ts = try apply(&copy, Time(flicks: k * frame.flicks))
                return copy.trimmedTracksAreSound(ts) ? .success(copy) : .failure(EditError.noRoom)
            } catch {
                return .failure(error)
            }
        }
        if case .success(let done) = attempt(asked) { self = done; return }
        let sign: Int64 = asked > 0 ? 1 : -1
        var best: Project
        switch attempt(sign) {
        case .failure(let error): throw error
        case .success(let done): best = done
        }
        // Between `low` frames (they work) and `high` (they don't).
        var low: Int64 = 1, high = abs(asked)
        while high - low > 1 {
            let mid = low + (high - low) / 2
            if case .success(let done) = attempt(mid * sign) { low = mid; best = done } else { high = mid }
        }
        self = best
    }

    // MARK: Roll

    /// Moves the cut between a clip and the clip that touches it on its right to a time (snapped to frames). The
    /// clip's group gets longer or shorter at its end, the right clip's group at its start; nothing else moves.
    /// `noEditPoint` when no clip touches it on the right, `noRoom` when the cut can't move that way at all.
    /// Gives the two clips as they are after.
    @discardableResult
    public mutating func roll(_ leftClipID: UUID, to time: Time) throws -> (left: Clip, right: Clip) {
        let at = try located(leftClipID)
        let clips = tracks[at.track].clips
        guard at.clip + 1 < clips.count, clips[at.clip + 1].start == clips[at.clip].end else {
            throw EditError.noEditPoint
        }
        let rightID = clips[at.clip + 1].id
        let cut = clips[at.clip].end
        _ = try unlockedGroup(leftClipID)
        _ = try unlockedGroup(rightID)
        try trimByFrames(framesBetween(cut, settings.frameRate.snap(time))) { p, delta in
            let lefts = try p.unlockedGroup(leftClipID), rights = try p.unlockedGroup(rightID)
            for g in lefts {
                var clip = p.tracks[g.track].clips[g.clip]
                clip.duration += delta
                if clip.duration > .zero { p.clampFades(&clip) }
                p.tracks[g.track].clips[g.clip] = clip
            }
            for g in rights { p.tracks[g.track].clips[g.clip] = p.headTrimmed(p.tracks[g.track].clips[g.clip], by: delta) }
            return Set((lefts + rights).map(\.track))
        }
        guard let left = clip(leftClipID), let right = clip(rightID) else { throw EditError.noSuchClip }
        return (left, right)
    }

    // MARK: Slip

    /// Plays an earlier (negative) or later part of the media in the same place and length: the media moves under
    /// the clip by `offset` of timeline time (snapped to frames; times the clip's speed in the media). Its linked
    /// clips slip with it. `noRoom` at the ends of the media, and for a picture or title (no media to slip).
    @discardableResult
    public mutating func slip(_ clipID: UUID, by offset: Time) throws -> Clip {
        let group = try unlockedGroup(clipID)
        guard group.contains(where: { sourceLength(of: tracks[$0.track].clips[$0.clip]) != nil }) else {
            throw EditError.noRoom
        }
        try trimByFrames(framesBetween(.zero, settings.frameRate.snap(offset))) { p, delta in
            let group = try p.unlockedGroup(clipID)
            for g in group {
                var clip = p.tracks[g.track].clips[g.clip]
                guard p.sourceLength(of: clip) != nil else { continue }
                let raw = clip.sourceStart + delta.scaled(by: clip.speed)
                clip.sourceStart = raw >= Time(flicks: -64) ? max(.zero, raw) : raw
                p.tracks[g.track].clips[g.clip] = clip
            }
            return Set(group.map(\.track))
        }
        guard let clip = clip(clipID) else { throw EditError.noSuchClip }
        return clip
    }

    /// Slips a clip so it starts at this time of its media (to the nearest whole frame of slip).
    @discardableResult
    public mutating func slip(_ clipID: UUID, toSourceStart sourceStart: Time) throws -> Clip {
        guard let clip = clip(clipID) else { throw EditError.noSuchClip }
        return try slip(clipID, by: (sourceStart - clip.sourceStart).scaled(by: 1 / clip.speed))
    }

    // MARK: Slide

    /// Moves a clip (and its group) by `offset` (snapped to frames) between its neighbours: a clip that touches it
    /// on the left gets longer or shorter at its end, one that touches it on the right at its start (with their
    /// groups), so the clip keeps touching them. Where nothing touches it, it moves into the free space there. The
    /// part of its media it plays stays. `noRoom` when it can't move that way at all.
    @discardableResult
    public mutating func slide(_ clipID: UUID, by offset: Time) throws -> Clip {
        let group = try unlockedGroup(clipID)
        let moving = Set(group.map { tracks[$0.track].clips[$0.clip].id })
        var lefts = Set<UUID>(), rights = Set<UUID>()
        for g in group {
            let clips = tracks[g.track].clips
            if g.clip > 0, clips[g.clip - 1].end == clips[g.clip].start {
                for n in try unlockedGroup(clips[g.clip - 1].id) { lefts.insert(tracks[n.track].clips[n.clip].id) }
            }
            if g.clip + 1 < clips.count, clips[g.clip + 1].start == clips[g.clip].end {
                for n in try unlockedGroup(clips[g.clip + 1].id) { rights.insert(tracks[n.track].clips[n.clip].id) }
            }
        }
        try trimByFrames(framesBetween(.zero, settings.frameRate.snap(offset))) { p, delta in
            var ts = Set<Int>()
            for id in moving.union(lefts).union(rights) {
                let at = try p.located(id)
                ts.insert(at.track)
                var clip = p.tracks[at.track].clips[at.clip]
                if moving.contains(id) {
                    clip.start += delta
                } else if lefts.contains(id) {
                    clip.duration += delta
                    if clip.duration > .zero { p.clampFades(&clip) }
                } else {
                    clip = p.headTrimmed(clip, by: delta)
                }
                p.tracks[at.track].clips[at.clip] = clip
            }
            return ts
        }
        guard let clip = clip(clipID) else { throw EditError.noSuchClip }
        return clip
    }

    /// Slides a clip so it starts at this time.
    @discardableResult
    public mutating func slide(_ clipID: UUID, toStart start: Time) throws -> Clip {
        guard let clip = clip(clipID) else { throw EditError.noSuchClip }
        return try slide(clipID, by: settings.frameRate.snap(start) - clip.start)
    }

    // MARK: Ripple trims

    /// Drags a clip's left edge to a time with a ripple: the clip stays where it starts and loses (or gains) that
    /// much of the start of its media, and everything after it on its tracks (and the tracks of linked clips there)
    /// moves earlier (or later) by the same. `noRoom` at the start of the media or the clip's one-frame minimum.
    @discardableResult
    public mutating func rippleTrimStart(_ clipID: UUID, to time: Time) throws -> Clip {
        let at = try located(clipID)
        let start = tracks[at.track].clips[at.clip].start
        _ = try unlockedGroup(clipID)
        try trimByFrames(framesBetween(start, settings.frameRate.snap(time))) { p, delta in
            let group = try p.unlockedGroup(clipID)
            let oldEnd = p.tracks[group[0].track].clips[group[0].clip].end
            for g in group {
                var clip = p.headTrimmed(p.tracks[g.track].clips[g.clip], by: delta)
                clip.start -= delta
                p.tracks[g.track].clips[g.clip] = clip
            }
            try p.rippleShift(tracks: Set(group.map(\.track)), from: oldEnd, by: .zero - delta)
            return Set(p.tracks.indices)
        }
        guard let clip = clip(clipID) else { throw EditError.noSuchClip }
        return clip
    }

    /// Drags a clip's right edge to a time with a ripple (`trimEnd(_:to:ripple: true)`), but refuses with `noRoom`
    /// when the edge can't move that way at all.
    @discardableResult
    public mutating func rippleTrimEnd(_ clipID: UUID, to time: Time) throws -> Clip {
        let at = try located(clipID)
        let end = tracks[at.track].clips[at.clip].end
        _ = try unlockedGroup(clipID)
        try trimByFrames(framesBetween(end, settings.frameRate.snap(time))) { p, delta in
            let clip = try p.trimEnd(clipID, to: end + delta, ripple: true)
            guard clip.end == end + delta else { throw EditError.noRoom }
            return Set(p.tracks.indices)
        }
        guard let clip = clip(clipID) else { throw EditError.noSuchClip }
        return clip
    }

    // MARK: Edit points

    /// Every place a clip starts or ends, on any track, and the start of the timeline: sorted, each once.
    public func editPoints() -> [Time] {
        var points: Set<Time> = [.zero]
        for track in tracks {
            for clip in track.clips {
                points.insert(clip.start)
                points.insert(clip.end)
            }
        }
        return points.sorted()
    }

    /// The next edit point after a time, or the last one before it (for jumping the playhead between cuts).
    public func editPoint(_ direction: EditDirection, from time: Time) -> Time? {
        let points = editPoints()
        switch direction {
        case .next: return points.first { $0 > time }
        case .previous: return points.last { $0 < time }
        }
    }
}
