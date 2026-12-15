import Foundation

// In and out marks (as in Premiere): on the timeline (`Project.inPoint` / `outPoint`) for lift, extract, fit to fill
// and exporting a part; in media files (`Project.sourceMarks`) for the source viewer and three-point edits.
//
// - Marks are on frames. The out mark is where the marked part ENDS (the first frame not in it): to include the
//   frame under the playhead, mark out at the playhead plus one frame (EditorModel.markOut does).
// - An in mark after the out mark (or the other way round) drops the other mark.
// - Lift removes the marked part from the chosen tracks and leaves a gap; extract also closes the gap. Clips across
//   the marks are cut there. Linked clips of what is cut are cut on their tracks too, so link groups stay together;
//   the edit is refused (`trackLocked`) if one of those tracks is locked.
// - A three-point edit (`sourceEdit`) puts the marked part of a media file (all of it when unmarked) at the timeline
//   in mark, else ending at the timeline out mark, else at the playhead. A video with sound goes on a video and an
//   audio track, linked, as `insert` does. Fit to fill changes the speed so it fills the timeline in to out.

/// In and out marks in one media file, in the file's own time.
public struct SourceMarks: Hashable, Codable, Sendable {
    public var mediaID: UUID
    public var inPoint: Time?
    public var outPoint: Time?

    public init(mediaID: UUID, inPoint: Time? = nil, outPoint: Time? = nil) {
        self.mediaID = mediaID; self.inPoint = inPoint; self.outPoint = outPoint
    }
}

/// How a three-point edit makes room on the timeline.
public enum SourceEditMode: String, Codable, CaseIterable, Sendable {
    /// Pushes what comes after it later (and cuts a clip the in point falls inside).
    case insert
    /// Replaces what it covers.
    case overwrite

    public var title: String { self == .insert ? "Insert" : "Overwrite" }
}

extension Project {
    // MARK: Timeline marks

    /// From the in mark (or the start) to the out mark (or the end of the timeline); nil with no marks, or when
    /// that is empty. For exporting in to out: `ExportRange.range(markedRange)`.
    public var markedRange: TimeRange? {
        guard inPoint != nil || outPoint != nil else { return nil }
        let start = inPoint ?? .zero, end = outPoint ?? duration
        guard end > start else { return nil }
        return TimeRange(start: start, end: end)
    }

    /// Sets (nil: clears) the in mark, snapped to frames. An out mark at or before it is dropped.
    public mutating func setInPoint(_ time: Time?) {
        inPoint = time.map { max(.zero, settings.frameRate.snap($0)) }
        if let i = inPoint, let o = outPoint, o <= i { outPoint = nil }
    }

    /// Sets (nil: clears) the out mark, where the marked part ends, snapped to frames. An in mark at or after it is
    /// dropped; an out mark at zero is none.
    public mutating func setOutPoint(_ time: Time?) {
        outPoint = time.map { max(.zero, settings.frameRate.snap($0)) }
        if outPoint == .zero { outPoint = nil }
        if let i = inPoint, let o = outPoint, o <= i { inPoint = nil }
    }

    public mutating func clearInOut() { inPoint = nil; outPoint = nil }

    /// Marks in and out around a clip (its link group shares its place).
    public mutating func markClip(_ clipID: UUID) throws {
        let at = try located(clipID)
        let clip = tracks[at.track].clips[at.clip]
        inPoint = clip.start
        outPoint = clip.end
    }

    // MARK: Lift and extract

    /// The tracks a lift or extract works on: the chosen ones (every unlocked track when nil) and the tracks of
    /// clips linked to clips it cuts. Refused when one of them is locked.
    func markedTracks(_ trackIDs: [UUID]?, _ range: TimeRange) throws -> Set<Int> {
        var ts: Set<Int>
        if let trackIDs {
            ts = Set(try trackIDs.map { try trackIndex($0) })
            guard !ts.contains(where: { tracks[$0].locked }) else { throw EditError.trackLocked }
        } else {
            ts = Set(tracks.indices.filter { !tracks[$0].locked })
        }
        var queue = Array(ts)
        while let t = queue.popLast() {
            for clip in tracks[t].clips where clip.range.overlaps(range) {
                guard let link = clip.linkID else { continue }
                for other in linkLocations(link) where !ts.contains(other.track) {
                    ts.insert(other.track)
                    queue.append(other.track)
                }
            }
        }
        guard !ts.contains(where: { tracks[$0].locked }) else { throw EditError.trackLocked }
        return ts
    }

    /// Removes the marked part (`markedRange`) from the tracks and leaves a gap: clips across the marks are cut
    /// there. `tracks` nil: every track that isn't locked. `noMarks` without marks. Gives the range removed.
    @discardableResult
    public mutating func lift(tracks trackIDs: [UUID]? = nil) throws -> TimeRange {
        guard let range = markedRange else { throw EditError.noMarks }
        let ts = try markedTracks(trackIDs, range)
        carve(tracks: ts.sorted(), range)
        return range
    }

    /// Removes the marked part and closes the gap: what comes after it on the tracks (and on the tracks of clips
    /// linked to what moves) moves earlier. The marks are kept.
    @discardableResult
    public mutating func extract(tracks trackIDs: [UUID]? = nil) throws -> TimeRange {
        guard let range = markedRange else { throw EditError.noMarks }
        let ts = try markedTracks(trackIDs, range)
        try transact { p in
            p.carve(tracks: ts.sorted(), range)
            try p.rippleShift(tracks: ts, from: range.end, by: .zero - range.duration)
        }
        return range
    }

    // MARK: Source marks

    public func sourceMarks(of mediaID: UUID) -> SourceMarks? { sourceMarks.first { $0.mediaID == mediaID } }

    private mutating func changeSourceMarks(_ mediaID: UUID, _ change: (inout SourceMarks, Time) -> Void) throws {
        guard let item = mediaItem(mediaID) else { throw EditError.noSuchMedia }
        guard item.kind == .video || item.kind == .audio else { throw EditError.wrongTrackKind }
        var marks = sourceMarks(of: mediaID) ?? SourceMarks(mediaID: mediaID)
        change(&marks, item.duration)
        sourceMarks.removeAll { $0.mediaID == mediaID }
        if marks.inPoint != nil || marks.outPoint != nil { sourceMarks.append(marks) }
    }

    /// Sets (nil: clears) a media file's in mark, in the file's time, snapped to frames and inside the file. Only
    /// video and sound files have marks (`wrongTrackKind` otherwise).
    public mutating func setSourceIn(_ mediaID: UUID, _ time: Time?) throws {
        let rate = settings.frameRate
        try changeSourceMarks(mediaID) { marks, length in
            marks.inPoint = time.map { rate.snap($0).clamped(.zero, max(.zero, length - rate.frame)) }
            if let i = marks.inPoint, let o = marks.outPoint, o <= i { marks.outPoint = nil }
        }
    }

    /// Sets (nil: clears) a media file's out mark (where the marked part ends), snapped to frames and inside the file.
    public mutating func setSourceOut(_ mediaID: UUID, _ time: Time?) throws {
        let rate = settings.frameRate
        try changeSourceMarks(mediaID) { marks, length in
            marks.outPoint = time.map { min(rate.snap($0), length) }
            if let o = marks.outPoint, o <= .zero { marks.outPoint = nil }
            if let i = marks.inPoint, let o = marks.outPoint, o <= i { marks.inPoint = nil }
        }
    }

    public mutating func clearSourceMarks(_ mediaID: UUID) { sourceMarks.removeAll { $0.mediaID == mediaID } }

    /// The marked part of a video or sound file (all of it where unmarked), in the file's time. nil for a picture,
    /// a title or no such media.
    public func sourceRange(of mediaID: UUID) -> TimeRange? {
        guard let item = mediaItem(mediaID), item.kind == .video || item.kind == .audio || item.kind == .sequence else { return nil }
        let marks = sourceMarks(of: mediaID)
        let start = min(marks?.inPoint ?? .zero, item.duration)
        let end = min(marks?.outPoint ?? item.duration, item.duration)
        return end > start ? TimeRange(start: start, end: end) : nil
    }

    // MARK: Three-point edit

    /// Puts the marked part of a media file on the timeline (a three-point edit). Where: the timeline's in mark;
    /// else ending at its out mark; else at `playhead`. How long: the source marks (all of the file where unmarked;
    /// a picture or title gets `stillDuration`); with in AND out marked on the timeline and no source out mark, the
    /// timeline's marked length (no further than the file goes).
    ///
    /// `videoTrack` takes the picture (a video, picture or title), `audioTrack` the sound (a sound file, or a
    /// video's sound): a video with sound given both goes on both, linked (as `insert` does); given only a video
    /// track its picture goes alone, silent; given only an audio track its sound goes alone.
    ///
    /// `fitToFill`: the clip fills the timeline's in to out exactly, its speed changed to fit (`noMarks` without
    /// both marks; `outOfRange` when that speed is outside `speedRange`).
    ///
    /// Gives the clips placed (the picture first). Throws `noSuchTrack` when no track fits the media.
    @discardableResult
    public mutating func sourceEdit(media mediaID: UUID, mode: SourceEditMode, at playhead: Time,
                                    videoTrack: UUID?, audioTrack: UUID?, fitToFill: Bool = false) throws -> [Clip] {
        guard let item = mediaItem(mediaID) else { throw EditError.noSuchMedia }
        let rate = settings.frameRate
        let v = try videoTrack.map { try trackIndex($0) }.flatMap { Project.fits(item, on: .video) ? $0 : nil }
        let a = try audioTrack.map { try trackIndex($0) }.flatMap { Project.fits(item, on: .audio) ? $0 : nil }
        for t in [v, a].compactMap({ $0 }) {
            guard tracks[t].kind == (t == v ? .video : .audio) else { throw EditError.wrongTrackKind }
            guard !tracks[t].locked else { throw EditError.trackLocked }
        }
        guard v != nil || a != nil else { throw EditError.noSuchTrack }
        try checkPlaceable(item)

        // The part of the media, and the clip's length and speed.
        let hasLength = item.kind == .video || item.kind == .audio || item.kind == .sequence
        let marks = sourceMarks(of: mediaID)
        var sourceStart = Time.zero
        var duration: Time
        var speed = 1.0
        if fitToFill {
            guard let i = inPoint, let o = outPoint, o > i else { throw EditError.noMarks }
            duration = o - i
            if hasLength {
                guard let source = sourceRange(of: mediaID) else { throw EditError.outOfRange }
                sourceStart = source.start
                speed = Double(source.duration.flicks) / Double(duration.flicks)
                guard Project.speedRange.contains(speed) else { throw EditError.outOfRange }
            }
        } else if hasLength {
            guard var source = sourceRange(of: mediaID) else { throw EditError.outOfRange }
            if marks?.outPoint == nil, let i = inPoint, let o = outPoint, o > i {
                source.duration = min(source.duration, o - i)
            }
            sourceStart = source.start
            duration = Time(flicks: frames(in: source.duration, speed: 1) * frame.flicks)
        } else {
            duration = rate.floor(Project.stillDuration)
            if let i = inPoint, let o = outPoint, o > i { duration = o - i }
        }
        guard duration >= frame else { throw EditError.outOfRange }

        // Where it goes.
        var start = rate.snap(playhead)
        if let i = inPoint { start = i } else if let o = outPoint { start = o - duration }
        start = max(.zero, start)

        var clip = Clip(mediaID: mediaID, start: start, duration: duration, sourceStart: sourceStart, speed: speed)
        clip.transform.fit = settings.defaultFit
        if item.kind == .title {
            clip.title = tracks.lazy.flatMap(\.clips).first { $0.mediaID == mediaID }?.title ?? TitleContent(text: item.name)
            clip.graphic = placedGraphic(of: mediaID)
        }
        return try transact { p in
            var items: [(clip: Clip, track: Int)] = []
            if let v {
                var picture = clip
                if item.kind == .video, item.hasAudio, a == nil { picture.muted = true }
                items.append((picture, v))
            }
            if let a {
                var sound = clip
                sound.id = UUID()
                sound.transform = .identity
                // A file with several sound tracks: one clip per stream from `a` down, or one of them all.
                items += p.streamSoundClips(sound, item: item, layout: p.settings.audioStreamLayout, first: a, freeOver: nil)
            }
            if items.count > 1 {
                let link = UUID()
                for i in items.indices { items[i].clip.linkID = link }
            }
            return try p.placeTogether(items, mode: mode == .insert ? .ripple : .overwrite)
        }
    }
}
