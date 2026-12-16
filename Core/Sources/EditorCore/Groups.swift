import Foundation

// Groups, as Premiere's Group (⌘G) and Ungroup (⇧⌘G): clips with the same `Clip.groupID` are selected, moved,
// trimmed at the group's outer edges, deleted, copied and duplicated together. Unlike a link group (Links.swift) a
// group's clips may be anywhere: on any track, at any time, of any length. The two work together: a clip's links
// always come along, so a group holds whole link groups.
//
// Rules worth knowing:
// - Grouping clips that are already in groups makes one group of all of them (groups don't nest).
// - A group id that only one clip has (the others were deleted, or went into a nested sequence) counts as no
//   group; `pruneGroups()` takes such ids away.
// - The plain one-clip edits (`move`, `trimStart`, `trimEnd`, `remove`…) still act on one clip and its links only,
//   as Premiere's Option-click into a group. The group edits here are what a drag on a grouped clip uses.
// - Nesting and unnesting ungroup the clips that go into or come out of the nested sequence. A copy made by
//   `duplicate(_:)` is in no group; pasted or duplicated groups (Clipboard.swift) become new groups of their own.
// - Splitting a grouped clip keeps both halves in the group.
extension Project {
    /// Where each clip of a group is.
    func groupLocations(_ group: UUID) -> [(track: Int, clip: Int)] {
        var out: [(track: Int, clip: Int)] = []
        for (t, track) in tracks.enumerated() {
            for (c, clip) in track.clips.enumerated() where clip.groupID == group { out.append((t, c)) }
        }
        return out
    }

    /// Clip ids and every clip that goes with them: the clips linked to them and the clips grouped with them (and,
    /// in turn, theirs). In timeline order: by track, then by time. Ids of clips that aren't there are left out.
    public func selectionClosure(_ clipIDs: [UUID]) -> [UUID] {
        var byLink: [UUID: [UUID]] = [:], byGroup: [UUID: [UUID]] = [:]
        var clips: [UUID: Clip] = [:]
        var order: [UUID: Int] = [:]
        for track in tracks {
            for clip in track.clips {
                order[clip.id] = order.count
                clips[clip.id] = clip
                if let l = clip.linkID { byLink[l, default: []].append(clip.id) }
                if let g = clip.groupID { byGroup[g, default: []].append(clip.id) }
            }
        }
        var seen = Set<UUID>(), queue = clipIDs.filter { clips[$0] != nil }
        while let id = queue.popLast() {
            guard seen.insert(id).inserted, let clip = clips[id] else { continue }
            if let l = clip.linkID { queue += byLink[l] ?? [] }
            if let g = clip.groupID { queue += byGroup[g] ?? [] }
        }
        return seen.sorted { order[$0]! < order[$1]! }
    }

    /// The clip and every clip that goes with it (its group and links), the clip first; none when there is no such
    /// clip. For showing a group selected when one of its clips is tapped.
    public func groupedClips(of clipID: UUID) -> [Clip] {
        guard let clip = clip(clipID) else { return [] }
        return [clip] + selectionClosure([clipID]).filter { $0 != clipID }.compactMap { self.clip($0) }
    }

    /// The group a clip is in, if any (an id that only this clip has counts as none).
    public func group(of clipID: UUID) -> UUID? {
        guard let g = clip(clipID)?.groupID else { return nil }
        return groupLocations(g).count > 1 ? g : nil
    }

    public func isGrouped(_ clipID: UUID) -> Bool { group(of: clipID) != nil }

    /// Throws if a clip of these isn't there or is on a locked track.
    private func unlockedClips(_ ids: [UUID]) throws -> [(track: Int, clip: Int)] {
        let at = try ids.map { try located($0) }
        guard !at.contains(where: { tracks[$0.track].locked }) else { throw EditError.trackLocked }
        return at
    }

    // MARK: Group and ungroup

    /// Groups clips (with the clips linked to them; clips already in groups bring their groups along: one group of
    /// all of them). Needs at least two clips that aren't one link group (`notGroupable`), none on a locked track.
    /// Gives the group's id.
    @discardableResult
    public mutating func group(_ clipIDs: [UUID]) throws -> UUID {
        for id in clipIDs { _ = try located(id) }
        let ids = selectionClosure(clipIDs)
        let at = try unlockedClips(ids)
        // Two separate things at least: two link groups, or clips that aren't linked.
        let units = Set(at.map { tracks[$0.track].clips[$0.clip] }.map { $0.linkID ?? $0.id })
        guard units.count > 1 else { throw EditError.notGroupable }
        let group = UUID()
        for a in at { tracks[a.track].clips[a.clip].groupID = group }
        return group
    }

    /// Ungroups the groups these clips are in (each whole group comes apart). Nothing happens to clips that aren't
    /// grouped. Refused (`trackLocked`) when a clip of such a group is on a locked track.
    public mutating func ungroup(_ clipIDs: [UUID]) throws {
        for id in clipIDs { _ = try located(id) }
        let groups = Set(clipIDs.compactMap { clip($0)?.groupID })
        let at = groups.flatMap { groupLocations($0) }
        guard !at.contains(where: { tracks[$0.track].locked }) else { throw EditError.trackLocked }
        for a in at { tracks[a.track].clips[a.clip].groupID = nil }
    }

    /// Takes away group ids that only one clip has.
    mutating func pruneGroups() {
        var count: [UUID: Int] = [:]
        for track in tracks { for clip in track.clips { if let g = clip.groupID { count[g, default: 0] += 1 } } }
        guard count.values.contains(1) else { return }
        for t in tracks.indices {
            for c in tracks[t].clips.indices {
                if let g = tracks[t].clips[c].groupID, count[g] == 1 { tracks[t].clips[c].groupID = nil }
            }
        }
    }

    // MARK: Several clips at once (a selection or a group)

    /// The track index `offset` tracks of the same kind away from `t` (up for video, down for audio): the list of
    /// tracks of a kind is in drawing order for video and from the top for audio.
    private func track(_ t: Int, movedBy offset: Int) throws -> Int {
        guard offset != 0 else { return t }
        let same = tracks.indices.filter { tracks[$0].kind == tracks[t].kind }
        guard let i = same.firstIndex(of: t), same.indices.contains(i + offset) else { throw EditError.noSuchTrack }
        return same[i + offset]
    }

    /// Moves clips, with their links and groups, by a time (snapped to frames; never before the start) and by a
    /// number of tracks: video clips `videoTracks` tracks up (negative: down), sound clips `audioTracks` tracks
    /// down. `noSuchTrack` when there is no track that far. They keep their places relative to each other.
    /// `mode`: `.nearestFree` finds the nearest time where every clip fits; `.overwrite` replaces what they cover;
    /// `.ripple` pushes later clips on their tracks along by the moved stretch (the earliest start to the latest
    /// end). Gives the moved clips' ids, in timeline order.
    @discardableResult
    public mutating func move(clips clipIDs: [UUID], by delta: Time, videoTracks: Int = 0, audioTracks: Int = 0,
                              mode: PlaceMode = .nearestFree) throws -> [UUID] {
        for id in clipIDs { _ = try located(id) }
        let ids = selectionClosure(clipIDs)
        guard !ids.isEmpty else { throw EditError.noSuchClip }
        let at = try unlockedClips(ids)
        var items: [(clip: Clip, track: Int)] = try at.map { a in
            let offset = tracks[a.track].kind == .video ? videoTracks : audioTracks
            return (tracks[a.track].clips[a.clip], try track(a.track, movedBy: offset))
        }
        guard !items.contains(where: { tracks[$0.track].locked }) else { throw EditError.trackLocked }
        let earliest = items.map(\.clip.start).min()!
        let d = max(settings.frameRate.snap(delta), .zero - earliest)
        return try transact { p in
            let moving = Set(ids)
            for t in Set(at.map(\.track)) { p.tracks[t].clips.removeAll { moving.contains($0.id) } }
            let shift = try p.makeRoom(for: items.map { ($0.clip.range, $0.track) }, by: d, mode: mode)
            for i in items.indices { items[i].clip.start += shift }
            p.put(items)
            return ids
        }
    }

    /// Makes room for clips about to be put on tracks, each moved by `delta` (with `.nearestFree`, the nearest
    /// delta at which they all fit, which is given back).
    mutating func makeRoom(for items: [(range: TimeRange, track: Int)], by delta: Time, mode: PlaceMode) throws -> Time {
        guard !items.isEmpty else { return delta }
        switch mode {
        case .nearestFree:
            return nearestFreeDelta(items, desired: delta)
        case .overwrite:
            // Clips at the same place (a link group) are carved together, so their own links hold.
            var byRange: [TimeRange: Set<Int>] = [:]
            for (range, t) in items { byRange[TimeRange(start: range.start + delta, duration: range.duration), default: []].insert(t) }
            for (range, ts) in byRange.sorted(by: { $0.key.start < $1.key.start }) { carve(tracks: ts.sorted(), range) }
        case .ripple:
            let start = items.map(\.range.start).min()! + delta
            let span = items.map(\.range.end).max()! + delta - start
            let ts = Set(items.map(\.track))
            // A clip the point falls inside is cut there (with its linked clips); its second half moves along.
            for t in ts.sorted() {
                if let inside = tracks[t].clips.first(where: { $0.start < start && $0.end > start }) {
                    _ = try split(inside.id, at: start)
                }
            }
            try rippleShift(tracks: ts, from: start, by: span)
        }
        return delta
    }

    /// The delta nearest to `desired` at which every range, moved by it, is free on its track and starts at or
    /// after zero. One always exists (after everything).
    func nearestFreeDelta(_ items: [(range: TimeRange, track: Int)], desired: Time) -> Time {
        let floor = .zero - items.map(\.range.start).min()!
        func fits(_ d: Time) -> Bool {
            guard d >= floor else { return false }
            for (range, t) in items {
                let moved = TimeRange(start: range.start + d, duration: range.duration)
                if tracks[t].clips.contains(where: { $0.range.overlaps(moved) }) { return false }
            }
            return true
        }
        let want = max(desired, floor)
        if fits(want) { return want }
        // The free deltas are stretches whose ends are where a moved clip touches a clip that stays.
        var candidates: Set<Time> = [floor]
        for (range, t) in items {
            for other in tracks[t].clips {
                candidates.insert(other.end - range.start)
                candidates.insert(other.start - range.end)
            }
        }
        let sorted = candidates.filter { $0 >= floor }.sorted {
            let a = abs(($0 - want).flicks), b = abs(($1 - want).flicks)
            return a != b ? a < b : $0 > $1
        }
        if let best = sorted.first(where: fits) { return best }
        // Not reached: after the last clip of every track is always free.
        let last = items.map { (range, t) in (tracks[t].clips.last?.end ?? .zero) - range.start }.max() ?? .zero
        return max(last, floor)
    }

    /// Puts clips on tracks (room made already) and keeps each track in time order.
    mutating func put(_ items: [(clip: Clip, track: Int)]) {
        for (clip, t) in items { tracks[t].clips.append(clip) }
        for t in Set(items.map(\.track)) { tracks[t].clips.sort { $0.start < $1.start } }
    }

    /// A drag of a clip that may be grouped: an ungrouped clip moves as `move(_:toTrack:start:mode:)`; a grouped
    /// one takes its whole group along, by the same time and the same number of tracks of its kind (as
    /// `move(clips:…)`). Gives the clip asked for, where it ended up.
    @discardableResult
    public mutating func moveGrouped(_ clipID: UUID, toTrack trackID: UUID, start: Time,
                                     mode: PlaceMode = .nearestFree) throws -> Clip {
        guard isGrouped(clipID) else { return try move(clipID, toTrack: trackID, start: start, mode: mode) }
        let from = try located(clipID)
        let t = try trackIndex(trackID)
        guard tracks[t].kind == tracks[from.track].kind else { throw EditError.wrongTrackKind }
        let same = tracks.indices.filter { tracks[$0].kind == tracks[t].kind }
        let offset = (same.firstIndex(of: t) ?? 0) - (same.firstIndex(of: from.track) ?? 0)
        let clip = tracks[from.track].clips[from.clip]
        let delta = settings.frameRate.snap(start) - clip.start
        let video = tracks[t].kind == .video
        try move(clips: [clipID], by: delta, videoTracks: video ? offset : 0, audioTracks: video ? 0 : offset, mode: mode)
        guard let moved = self.clip(clipID) else { throw EditError.noSuchClip }
        return moved
    }

    /// Drags the start of a clip that may be grouped. For the clip(s) of a group that start where the group starts,
    /// the group's left edge: they are all trimmed to the same time, as far as every one of them can go. Any other
    /// clip (not grouped, or inside its group) is trimmed alone, as `trimStart`.
    @discardableResult
    public mutating func trimGroupStart(_ clipID: UUID, to time: Time) throws -> Clip {
        let members = groupedClips(of: clipID)
        guard isGrouped(clipID), let clip = members.first else { return try trimStart(clipID, to: time) }
        let edge = members.map(\.start).min()!
        guard clip.start == edge else { return try trimStart(clipID, to: time) }
        let ends = members.filter { $0.start == edge }
        let target = settings.frameRate.snap(time)
        // Where each one alone would stop; the one that stops first sets it for all.
        let reached = try ends.map { c -> Time in var copy = self; return try copy.trimStart(c.id, to: target).start }
        let common = target < edge ? reached.max()! : reached.min()!
        return try transact { p in
            for c in ends { try p.trimStart(c.id, to: common) }
            guard let out = p.clip(clipID) else { throw EditError.noSuchClip }
            return out
        }
    }

    /// Drags the end of a clip that may be grouped: the group's right edge for the clips that end where the group
    /// ends (all trimmed to the same time, as far as every one can go), else the clip alone, as `trimEnd`.
    @discardableResult
    public mutating func trimGroupEnd(_ clipID: UUID, to time: Time) throws -> Clip {
        let members = groupedClips(of: clipID)
        guard isGrouped(clipID), let clip = members.first else { return try trimEnd(clipID, to: time) }
        let edge = members.map(\.end).max()!
        guard clip.end == edge else { return try trimEnd(clipID, to: time) }
        let ends = members.filter { $0.end == edge }
        let target = settings.frameRate.snap(time)
        let reached = try ends.map { c -> Time in var copy = self; return try copy.trimEnd(c.id, to: target).end }
        let common = target > edge ? reached.min()! : reached.max()!
        return try transact { p in
            for c in ends { try p.trimEnd(c.id, to: common) }
            guard let out = p.clip(clipID) else { throw EditError.noSuchClip }
            return out
        }
    }

    /// Removes clips with their links and groups. With `ripple`, each stretch they leave empty on all of their
    /// tracks is closed (later clips on those tracks, and on the tracks of clips linked to those, move earlier); a
    /// stretch where a clip stays on one of those tracks is left as a gap.
    public mutating func remove(clips clipIDs: [UUID], ripple: Bool = false) throws {
        for id in clipIDs { _ = try located(id) }
        let ids = selectionClosure(clipIDs)
        guard !ids.isEmpty else { throw EditError.noSuchClip }
        let at = try unlockedClips(ids)
        let ranges = at.map { tracks[$0.track].clips[$0.clip].range }
        let ts = Set(at.map(\.track))
        try transact { p in
            let gone = Set(ids)
            for t in ts { p.tracks[t].clips.removeAll { gone.contains($0.id) } }
            guard ripple else { return }
            for gap in Project.union(ranges).reversed() {
                if ts.contains(where: { t in p.tracks[t].clips.contains { $0.range.overlaps(gap) } }) { continue }
                // A linked clip in the way on another track leaves this gap as it is.
                var copy = p
                if (try? copy.rippleShift(tracks: ts, from: gap.end, by: .zero - gap.duration)) != nil { p = copy }
            }
        }
    }

    /// Ranges joined where they overlap or touch, in time order.
    static func union(_ ranges: [TimeRange]) -> [TimeRange] {
        var out: [TimeRange] = []
        for r in ranges.sorted(by: { $0.start < $1.start }) where r.duration > .zero {
            if let last = out.last, r.start <= last.end {
                out[out.count - 1] = TimeRange(start: last.start, end: max(last.end, r.end))
            } else {
                out.append(r)
            }
        }
        return out
    }
}

// MARK: Close gaps

extension Project {
    /// Closes every gap on a track (before its first clip too), as Premiere's Close Gap: what follows each gap moves
    /// back to the clip before it, and the clips linked to them on other tracks move along. A gap whose closing
    /// would push a linked clip into another one is left as it is. Gives how many gaps were closed. (The Windows
    /// app had it first: Windows/core/src/groups.rs.)
    @discardableResult
    public mutating func closeGaps(on trackID: UUID) throws -> Int {
        let t = try locatedTrack(trackID)
        guard !tracks[t].locked else { throw EditError.trackLocked }
        var gaps: [TimeRange] = []
        var end = Time.zero
        for clip in tracks[t].clips {
            if clip.start > end { gaps.append(TimeRange(start: end, end: clip.start)) }
            end = max(end, clip.end)
        }
        return transact { p in
            var closed = 0
            // From the last gap back, so the earlier gaps stay where they were found.
            for gap in gaps.reversed() {
                var copy = p
                if (try? copy.rippleShift(tracks: [t], from: gap.end, by: -gap.duration)) != nil {
                    p = copy
                    closed += 1
                }
            }
            return closed
        }
    }
}
