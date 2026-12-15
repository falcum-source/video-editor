import Foundation

public enum EditError: Error, Equatable {
    case noSuchClip, noSuchTrack, noSuchMedia, wrongTrackKind, trackLocked, outOfRange, lastTrack, noSound
    case noSuchEffect
    case noSuchMask
}

/// How a clip takes its place when something is already there.
public enum PlaceMode: Sendable {
    /// Goes to the nearest free space that fits.
    case nearestFree
    /// Pushes everything from that point on later.
    case ripple
    /// Replaces what it covers.
    case overwrite
}

extension Project {
    /// The length a picture gets when first placed.
    public static let stillDuration = Time(seconds: 5)
    public static let speedRange = 0.05...20.0

    var frame: Time { settings.frameRate.frame }

    func trackIndex(_ id: UUID) throws -> Int {
        guard let i = tracks.firstIndex(where: { $0.id == id }) else { throw EditError.noSuchTrack }
        return i
    }

    func located(_ clipID: UUID) throws -> (track: Int, clip: Int) {
        guard let at = locate(clipID) else { throw EditError.noSuchClip }
        return at
    }

    /// The media's length, or nil when it has none (a picture can be stretched to any length).
    func sourceLength(of clip: Clip) -> Time? {
        guard let item = mediaItem(clip.mediaID), item.kind != .image, item.kind != .title else { return nil }
        return item.duration
    }

    /// How many whole frames of timeline a stretch of media lasts at a speed. A sliver of slack (64 flicks, a tenth
    /// of a microsecond), so that rounding to whole flicks never costs a frame.
    func frames(in source: Time, speed: Double) -> Int64 {
        max(0, Int64(((Double(source.flicks) + 64) / (Double(frame.flicks) * speed)).rounded(.down)))
    }

    /// The kind of track a media file goes on when it is first placed.
    public static func trackKind(for media: MediaKind) -> TrackKind { media == .audio ? .audio : .video }

    /// Whether a media file can be on a track of this kind: video and pictures on video tracks; on audio tracks
    /// anything with sound (a video's sound can be used on its own, see `detachAudio`).
    public static func fits(_ item: MediaItem, on kind: TrackKind) -> Bool {
        switch kind {
        case .video: return item.kind != .audio
        case .audio: return item.kind == .audio || (item.kind == .video && item.hasAudio)  // never a title
        }
    }

    // MARK: Tracks

    /// Adds a track: a video track on top of the other video tracks, an audio track at the bottom.
    @discardableResult
    public mutating func addTrack(_ kind: TrackKind) -> UUID {
        let count = tracks.filter { $0.kind == kind }.count
        let track = Track(kind: kind, name: (kind == .video ? "V" : "A") + String(count + 1))
        if kind == .video {
            tracks.insert(track, at: tracks.firstIndex { $0.kind == .audio } ?? tracks.count)
        } else {
            tracks.append(track)
        }
        return track.id
    }

    public mutating func removeTrack(_ id: UUID) throws {
        let i = try trackIndex(id)
        guard tracks.filter({ $0.kind == tracks[i].kind }).count > 1 else { throw EditError.lastTrack }
        tracks.remove(at: i)
    }

    /// Moves a track up (positive) or down among the tracks of its kind. A higher video track is drawn over a
    /// lower one.
    public mutating func moveTrack(_ id: UUID, by offset: Int) throws {
        let from = try trackIndex(id)
        let same = tracks.indices.filter { tracks[$0].kind == tracks[from].kind }
        guard let place = same.firstIndex(of: from) else { throw EditError.noSuchTrack }
        let target = min(max(place + offset, 0), same.count - 1)
        guard target != place else { return }
        let track = tracks.remove(at: from)
        // Same-kind tracks sit together, so the new place among them is the new place in the whole list.
        tracks.insert(track, at: same[target])
    }

    // MARK: Placing

    /// Where a clip of this length can start on the track, as near to `desired` as possible without overlapping.
    public func nearestFreeStart(inTrack trackID: UUID, duration: Time, desired: Time, ignoring: UUID? = nil) -> Time {
        guard let track = track(trackID) else { return max(.zero, desired) }
        let want = max(.zero, settings.frameRate.snap(desired))
        var best: Time?
        func offer(_ low: Time, _ high: Time?) {   // a free stretch [low, high)
            if let high, high - low < duration { return }
            let start = high.map { want.clamped(low, $0 - duration) } ?? max(want, low)
            if best == nil || abs(start.flicks - want.flicks) < abs(best!.flicks - want.flicks) { best = start }
        }
        var cursor = Time.zero
        for clip in track.clips where clip.id != ignoring {
            offer(cursor, clip.start)
            cursor = clip.end
        }
        offer(cursor, nil)
        return best ?? cursor
    }

    /// Clears a stretch of a track: clips inside it go, clips reaching into it are cut back, a clip around it is cut in two.
    mutating func carve(track t: Int, _ range: TimeRange) {
        var out: [Clip] = []
        for clip in tracks[t].clips {
            guard clip.range.overlaps(range) else { out.append(clip); continue }
            if clip.start < range.start {
                var left = clip
                left.duration = range.start - clip.start
                left.fadeOut = .zero
                clampFades(&left)
                out.append(left)
            }
            if clip.end > range.end {
                var right = clip
                if clip.start < range.start { right.id = UUID(); right.renewEffectIDs() }
                right.sourceStart = clip.sourceTime(at: range.end)
                right.start = range.end
                right.duration = clip.end - range.end
                right.fadeIn = .zero
                right.transitionIn = nil
                clampFades(&right)
                out.append(right)
            }
        }
        tracks[t].clips = out
    }

    mutating func place(_ clip: Clip, track t: Int, mode: PlaceMode) -> Clip {
        var clip = clip
        clip.start = max(.zero, settings.frameRate.snap(clip.start))
        switch mode {
        case .nearestFree:
            clip.start = nearestFreeStart(inTrack: tracks[t].id, duration: clip.duration, desired: clip.start)
        case .overwrite:
            carve(track: t, clip.range)
        case .ripple:
            // A clip the point falls inside is cut there, and its second half moves along with the rest.
            if let inside = tracks[t].clips.first(where: { $0.range.contains(clip.start) && $0.start < clip.start }) {
                _ = try? split(inside.id, at: clip.start)
            }
            for i in tracks[t].clips.indices where tracks[t].clips[i].start >= clip.start {
                tracks[t].clips[i].start += clip.duration
            }
        }
        tracks[t].clips.append(clip)
        tracks[t].clips.sort { $0.start < $1.start }
        return clip
    }

    /// Puts a media file on a track as a new clip, using all of it.
    @discardableResult
    public mutating func insert(media mediaID: UUID, inTrack trackID: UUID, at start: Time,
                                mode: PlaceMode = .nearestFree) throws -> Clip {
        guard let item = mediaItem(mediaID) else { throw EditError.noSuchMedia }
        let t = try trackIndex(trackID)
        guard Project.fits(item, on: tracks[t].kind) else { throw EditError.wrongTrackKind }
        guard !tracks[t].locked else { throw EditError.trackLocked }
        let length = item.kind == .image || item.kind == .title ? Project.stillDuration : item.duration
        let duration = max(frame, settings.frameRate.floor(length))
        var clip = Clip(mediaID: mediaID, start: start, duration: duration)
        clip.transform.fit = settings.defaultFit
        if item.kind == .title {
            // A title placed again: the words and look of one already on the timeline.
            clip.title = tracks.lazy.flatMap(\.clips).first { $0.mediaID == mediaID }?.title ?? TitleContent(text: item.name)
        }
        return place(clip, track: t, mode: mode)
    }

    /// Puts a media file after the last clip of a track.
    @discardableResult
    public mutating func append(media mediaID: UUID, toTrack trackID: UUID) throws -> Clip {
        let end = try tracks[trackIndex(trackID)].end
        return try insert(media: mediaID, inTrack: trackID, at: end)
    }

    /// Moves a clip to a time, on its own track or another of the same kind.
    @discardableResult
    public mutating func move(_ clipID: UUID, toTrack trackID: UUID, start: Time,
                              mode: PlaceMode = .nearestFree) throws -> Clip {
        let from = try located(clipID)
        let t = try trackIndex(trackID)
        guard tracks[t].kind == tracks[from.track].kind else { throw EditError.wrongTrackKind }
        guard !tracks[t].locked, !tracks[from.track].locked else { throw EditError.trackLocked }
        var clip = tracks[from.track].clips.remove(at: from.clip)
        clip.start = start
        return place(clip, track: t, mode: mode)
    }

    /// A copy of a clip right after it on its track; what comes later on that track moves along.
    @discardableResult
    public mutating func duplicate(_ clipID: UUID) throws -> Clip {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        var copy = tracks[at.track].clips[at.clip]
        copy.id = UUID()
        copy.renewEffectIDs()
        copy.start = copy.end
        copy.transitionIn = nil
        return place(copy, track: at.track, mode: .ripple)
    }

    /// Puts a video clip's sound on an audio track as a clip of its own, so it can be cut or moved apart from the
    /// picture, and silences the video clip. Uses the first audio track that is free there, else adds one.
    @discardableResult
    public mutating func detachAudio(_ clipID: UUID) throws -> Clip {
        let at = try located(clipID)
        guard tracks[at.track].kind == .video else { throw EditError.wrongTrackKind }
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        let clip = tracks[at.track].clips[at.clip]
        guard let item = mediaItem(clip.mediaID), item.kind == .video, item.hasAudio, !clip.muted else {
            throw EditError.noSound
        }
        var target = tracks.firstIndex { track in
            track.kind == .audio && !track.locked && !track.clips.contains { $0.range.overlaps(clip.range) }
        }
        if target == nil {
            let id = addTrack(.audio)   // added after every other track, so `at` still points at the video clip
            target = tracks.firstIndex { $0.id == id }
        }
        guard let t = target else { throw EditError.noSuchTrack }
        var sound = clip
        sound.id = UUID()
        sound.opacity = 1
        sound.transform = .identity
        sound.color = .identity
        sound.title = nil
        sound.effects = []
        sound.keyframes = ClipKeyframes(volume: clip.keyframes.volume)
        sound.blendMode = .normal
        sound.masks = []
        // The sound's effects go with it (same ids: they move, they aren't copied).
        sound.audioEffects = clip.audioEffects
        tracks[at.track].clips[at.clip].muted = true
        tracks[at.track].clips[at.clip].audioEffects = []
        tracks[t].clips.append(sound)
        tracks[t].clips.sort { $0.start < $1.start }
        return sound
    }

    // MARK: Cutting

    /// Removes a clip. With `ripple`, what comes after it on the track closes the gap.
    public mutating func remove(_ clipID: UUID, ripple: Bool = false) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        let clip = tracks[at.track].clips.remove(at: at.clip)
        if ripple {
            for i in tracks[at.track].clips.indices where tracks[at.track].clips[i].start >= clip.end {
                tracks[at.track].clips[i].start -= clip.duration
            }
        }
    }

    /// Cuts a clip in two at a timeline time. Gives the ids of both halves (the first keeps the clip's id).
    @discardableResult
    public mutating func split(_ clipID: UUID, at time: Time) throws -> (left: UUID, right: UUID) {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        let clip = tracks[at.track].clips[at.clip]
        let cut = settings.frameRate.snap(time)
        guard cut > clip.start, cut < clip.end else { throw EditError.outOfRange }
        var left = clip, right = clip
        left.duration = cut - clip.start
        left.fadeOut = .zero
        clampFades(&left)
        right.id = UUID()
        right.renewEffectIDs()
        right.start = cut
        right.duration = clip.end - cut
        right.sourceStart = clip.sourceTime(at: cut)
        right.fadeIn = .zero
        right.transitionIn = nil
        clampFades(&right)
        tracks[at.track].clips[at.clip] = left
        tracks[at.track].clips.insert(right, at: at.clip + 1)
        return (left.id, right.id)
    }

    /// Cuts every clip under a time (on tracks that aren't locked).
    public mutating func splitAll(at time: Time) {
        let cut = settings.frameRate.snap(time)
        for track in tracks where !track.locked {
            if let clip = track.clip(at: cut), clip.start < cut { _ = try? split(clip.id, at: cut) }
        }
    }

    /// Drags a clip's left edge. It stops at the clip before it, at the start of the media and one frame before its end.
    @discardableResult
    public mutating func trimStart(_ clipID: UUID, to time: Time) throws -> Clip {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        var clip = tracks[at.track].clips[at.clip]
        var low = at.clip > 0 ? tracks[at.track].clips[at.clip - 1].end : Time.zero
        if sourceLength(of: clip) != nil {
            low = max(low, clip.start - Time(flicks: frames(in: clip.sourceStart, speed: clip.speed) * frame.flicks))
        }
        let start = settings.frameRate.snap(time).clamped(low, clip.end - frame)
        if sourceLength(of: clip) != nil {
            clip.sourceStart = max(.zero, clip.sourceStart + (start - clip.start).scaled(by: clip.speed))
        }
        clip.duration = clip.end - start
        clip.start = start
        clampFades(&clip)
        tracks[at.track].clips[at.clip] = clip
        return clip
    }

    /// Drags a clip's right edge. It stops at the end of the media and, unless `ripple` (later clips move along), at
    /// the next clip.
    @discardableResult
    public mutating func trimEnd(_ clipID: UUID, to time: Time, ripple: Bool = false) throws -> Clip {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        var clip = tracks[at.track].clips[at.clip]
        var high: Time?
        if let length = sourceLength(of: clip) {
            high = clip.start + Time(flicks: frames(in: length - clip.sourceStart, speed: clip.speed) * frame.flicks)
        }
        let next = at.clip + 1 < tracks[at.track].clips.count ? tracks[at.track].clips[at.clip + 1].start : nil
        if !ripple, let next { high = min(high ?? next, next) }
        var end = max(settings.frameRate.snap(time), clip.start + frame)
        if let high { end = min(end, max(high, clip.start + frame)) }
        let delta = end - clip.end
        clip.duration = end - clip.start
        clampFades(&clip)
        tracks[at.track].clips[at.clip] = clip
        if ripple {
            for i in tracks[at.track].clips.indices where i > at.clip { tracks[at.track].clips[i].start += delta }
        }
        return clip
    }

    /// Plays a clip faster or slower, keeping the same piece of the media. Later clips make room if it gets longer.
    @discardableResult
    public mutating func setSpeed(_ clipID: UUID, _ speed: Double) throws -> Clip {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        var clip = tracks[at.track].clips[at.clip]
        guard let length = sourceLength(of: clip) else { return clip }   // a picture has no speed
        let source = clip.sourceDuration
        clip.speed = min(max(speed, Project.speedRange.lowerBound), Project.speedRange.upperBound)
        clip.duration = max(frame, settings.frameRate.snap(source.scaled(by: 1 / clip.speed)))
        // Rounding to whole frames must not make it play past the end of its media: a frame less, or (for a clip
        // already one frame long) not quite as fast.
        let left = length - clip.sourceStart
        let slack = Time(flicks: 64)
        if clip.sourceDuration > left + slack {
            clip.duration = Time(flicks: max(1, frames(in: left, speed: clip.speed)) * frame.flicks)
            if clip.sourceDuration > left + slack {
                clip.speed = max(Project.speedRange.lowerBound, Double(left.flicks) / Double(clip.duration.flicks))
            }
        }
        clampFades(&clip)
        tracks[at.track].clips[at.clip] = clip
        if at.clip + 1 < tracks[at.track].clips.count {
            let overlap = clip.end - tracks[at.track].clips[at.clip + 1].start
            if overlap > .zero {
                for i in tracks[at.track].clips.indices where i > at.clip { tracks[at.track].clips[i].start += overlap }
            }
        }
        return clip
    }

    /// Changes a clip's look or sound (volume, opacity, position…). Its place and length can't be changed this way.
    public mutating func adjust(_ clipID: UUID, _ change: (inout Clip) -> Void) throws {
        let at = try located(clipID)
        let old = tracks[at.track].clips[at.clip]
        var clip = old
        change(&clip)
        clip.id = old.id; clip.mediaID = old.mediaID
        clip.start = old.start; clip.duration = old.duration; clip.sourceStart = old.sourceStart; clip.speed = old.speed
        clip.transitionIn = old.transitionIn
        clip.effects = old.effects; clip.keyframes = old.keyframes; clip.audioEffects = old.audioEffects
        // Blend mode and masks go through their own edits (setBlendMode, the mask edits).
        clip.blendMode = old.blendMode; clip.masks = old.masks
        clip.title = old.title == nil ? nil : clip.title?.clamped() ?? old.title
        clip.volume = clip.volume.isFinite ? min(max(clip.volume, 0), 4) : old.volume
        clip.opacity = clip.opacity.isFinite ? min(max(clip.opacity, 0), 1) : old.opacity
        clip.transform.scale = clip.transform.scale.isFinite ? min(max(clip.transform.scale, 0.01), 100) : old.transform.scale
        clip.color = clip.color.clamped()
        clampFades(&clip)
        tracks[at.track].clips[at.clip] = clip
    }

    // MARK: Snapping

    /// The times a dragged clip or edge can snap to: the start, every clip edge (but its own) and e.g. the playhead.
    public func snapPoints(ignoring clipID: UUID? = nil, extra: [Time] = []) -> [Time] {
        var points: Set<Time> = [.zero]
        for track in tracks {
            for clip in track.clips where clip.id != clipID {
                points.insert(clip.start)
                points.insert(clip.end)
            }
        }
        points.formUnion(extra)
        return points.sorted()
    }

    /// The nearest of `points` (sorted) within `tolerance`, if any.
    public static func snap(_ time: Time, to points: [Time], tolerance: Time) -> Time? {
        var low = 0, high = points.count
        while low < high {
            let mid = (low + high) / 2
            if points[mid] < time { low = mid + 1 } else { high = mid }
        }
        var best: Time?
        for i in [low - 1, low] where i >= 0 && i < points.count {
            let distance = abs(points[i].flicks - time.flicks)
            if distance <= tolerance.flicks, best == nil || distance < abs(best!.flicks - time.flicks) { best = points[i] }
        }
        return best
    }

    // MARK: Checking

    /// What is wrong with the project, if anything: used by the tests after every edit.
    public func problems() -> [String] {
        var out: [String] = []
        var seen = Set<UUID>(), effectsSeen = Set<UUID>()
        var masksSeen = Set<UUID>()
        var audioSeen = false
        for track in tracks {
            if track.kind == .audio { audioSeen = true } else if audioSeen { out.append("video track \(track.name) after an audio track") }
            var cursor = Time.zero
            for clip in track.clips {
                if !seen.insert(clip.id).inserted { out.append("clip id used twice") }
                if clip.start < cursor { out.append("clips overlap or are out of order on \(track.name)") }
                if clip.duration < frame { out.append("clip shorter than a frame on \(track.name)") }
                if clip.start != settings.frameRate.snap(clip.start) || clip.duration != settings.frameRate.snap(clip.duration) {
                    out.append("clip off the frame grid on \(track.name)")
                }
                guard let item = mediaItem(clip.mediaID) else { out.append("clip without media on \(track.name)"); continue }
                if !Project.fits(item, on: track.kind) { out.append("clip on the wrong kind of track \(track.name)") }
                if clip.sourceStart < .zero { out.append("clip starts before its media on \(track.name)") }
                // A sliver of slack for rounding to whole flicks.
                if clip.fadeIn < .zero || clip.fadeOut < .zero || clip.fadeIn + clip.fadeOut > clip.duration {
                    out.append("fades longer than the clip on \(track.name)")
                }
                if (item.kind == .title) != (clip.title != nil) { out.append("title without words, or words on a non-title") }
                if item.kind == .video || item.kind == .audio, clip.sourceStart + clip.sourceDuration > item.duration + Time(flicks: 128) {
                    out.append("clip runs past its media on \(track.name)")
                }
                out += effectProblems(clip, on: track, seen: &effectsSeen)
                out += maskProblems(clip, on: track, seen: &masksSeen)
                out += audioEffectProblems(clip, on: track, seen: &effectsSeen)
                cursor = clip.end
            }
        }
        if markers != markers.sorted(by: { $0.time < $1.time }) { out.append("markers out of order") }
        return out
    }
}
