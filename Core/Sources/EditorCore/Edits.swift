import Foundation

public enum EditError: Error, Equatable {
    case noSuchClip, noSuchTrack, noSuchMedia, wrongTrackKind, trackLocked, outOfRange, lastTrack, noSound
    case noSuchEffect
    case noSuchMask
    /// A linked clip stops the edit: another clip of its group is on the track it would go to, or a ripple would
    /// push a linked clip into another clip on its partner's track.
    case linkedClipInTheWay
    /// A ripple would push a sync-locked track's clips into a clip on it that doesn't move (Track.syncLocked).
    case syncLockedClipInTheWay
    /// `link` needs clips at the same place and length, each on a track of its own.
    case notLinkable
    /// A trim tool (roll, slip, slide, ripple trim) can't go even one frame further that way: the media, a
    /// neighbouring clip or a clip's one-frame minimum stops it (TrimTools.swift).
    case noRoom
    /// A roll needs a clip that touches the next clip on its track.
    case noEditPoint
    /// Lift, extract and fit to fill need in and out marks on the timeline (Marks.swift).
    case noMarks
    /// `group` needs clips of at least two different clips (a clip and the clips linked to it count as one).
    case notGroupable
    /// A paste was given a clipboard without clips (Clipboard.swift).
    case nothingToPaste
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

    /// The media's length, or nil when it has none (a picture can be stretched to any length, and so can a freeze
    /// frame).
    func sourceLength(of clip: Clip) -> Time? {
        guard let item = mediaItem(clip.mediaID), item.kind != .image, item.kind != .title, item.kind != .adjustment,
              !clip.freeze else { return nil }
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
        case .audio: return item.kind == .audio || ((item.kind == .video || item.kind == .sequence) && item.hasAudio)  // never a title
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
        // Its clips' links end (a picture whose sound clip goes with the track stays silent).
        for link in Set(tracks[i].clips.compactMap(\.linkID)) { dissolveLink(link) }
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
        guard let t = tracks.firstIndex(where: { $0.id == trackID }) else { return max(.zero, desired) }
        return nearestFreeStart(inTracks: [t], duration: duration, desired: desired, ignoring: ignoring)
    }

    /// The same over several tracks at once: a start where the stretch is free on every one of them (for clips
    /// linked together, which keep the same place).
    func nearestFreeStart(inTracks ts: [Int], duration: Time, desired: Time, ignoring: UUID? = nil) -> Time {
        let want = max(.zero, settings.frameRate.snap(desired))
        var best: Time?
        func offer(_ low: Time, _ high: Time?) {   // a free stretch [low, high)
            if let high, high - low < duration { return }
            let start = high.map { want.clamped(low, $0 - duration) } ?? max(want, low)
            if best == nil || abs(start.flicks - want.flicks) < abs(best!.flicks - want.flicks) { best = start }
        }
        var taken = ts.flatMap { tracks[$0].clips.filter { $0.id != ignoring }.map(\.range) }
        if ts.count > 1 { taken.sort { $0.start < $1.start } }
        var cursor = Time.zero
        for range in taken {
            offer(cursor, range.start)
            cursor = max(cursor, range.end)
        }
        offer(cursor, nil)
        return best ?? cursor
    }

    /// Clears a stretch of a track: clips inside it go, clips reaching into it are cut back, a clip around it is cut
    /// in two. The right halves of one link group get a new link id of their own (`newLinks`, by old link id).
    mutating func carve(track t: Int, _ range: TimeRange, newLinks: inout [UUID: UUID]) {
        var out: [Clip] = []
        for clip in tracks[t].clips {
            guard clip.range.overlaps(range) else { out.append(clip); continue }
            if clip.start < range.start {
                var left = clip
                left.rewindow(from: .zero, to: range.start - clip.start)
                left.duration = range.start - clip.start
                left.fadeOut = .zero
                clampFades(&left)
                out.append(left)
            }
            if clip.end > range.end {
                var right = clip
                if clip.start < range.start {
                    right.id = UUID()
                    right.renewEffectIDs()
                    if let old = clip.linkID {
                        let new = newLinks[old] ?? UUID()
                        newLinks[old] = new
                        right.linkID = new
                    }
                }
                right.rewindow(from: range.end - clip.start, to: clip.duration)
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

    /// Clears a stretch of several tracks. A link group cut into on all of its tracks is cut the same way
    /// everywhere and stays linked; a group cut into on only some of them is unlinked first (its picture is then
    /// silent where its sound clip is, see `dissolveLink`), as otherwise its clips would no longer match.
    mutating func carve(tracks ts: [Int], _ range: TimeRange) {
        let seed = Set(ts)
        var cutLinks = Set<UUID>()
        for t in seed {
            for clip in tracks[t].clips where clip.range.overlaps(range) { if let l = clip.linkID { cutLinks.insert(l) } }
        }
        for link in cutLinks where linkLocations(link).contains(where: { !seed.contains($0.track) }) {
            dissolveLink(link)
        }
        var newLinks: [UUID: UUID] = [:]
        for t in ts.sorted() where seed.contains(t) { carve(track: t, range, newLinks: &newLinks) }
    }

    /// Puts one clip on a track. If a ripple can't be done (a linked clip on a locked track, or in the way), it goes
    /// to the nearest free space instead.
    mutating func place(_ clip: Clip, track t: Int, mode: PlaceMode) -> Clip {
        var copy = self
        if let placed = try? copy.placeTogether([(clip, t)], mode: mode).first {
            self = copy
            return placed
        }
        return (try? placeTogether([(clip, t)], mode: .nearestFree).first) ?? clip
    }

    /// Puts clips that go together (one link group: the same start and length) each on its track, all at the same
    /// start, the first one's. Throws (with some of it done: callers work on a copy) if a ripple can't be done.
    mutating func placeTogether(_ items: [(clip: Clip, track: Int)], mode: PlaceMode) throws -> [Clip] {
        guard let first = items.first?.clip else { return [] }
        let ts = items.map(\.track)
        guard !ts.contains(where: { tracks[$0].locked }) else { throw EditError.trackLocked }
        guard Set(ts).count == ts.count else { throw EditError.linkedClipInTheWay }
        var start = max(.zero, settings.frameRate.snap(first.start))
        let duration = first.duration
        switch mode {
        case .nearestFree:
            start = nearestFreeStart(inTracks: ts, duration: duration, desired: start)
        case .overwrite:
            carve(tracks: ts, TimeRange(start: start, duration: duration))
        case .ripple:
            // A clip the point falls inside is cut there (with its linked clips), and its second half moves along
            // with the rest.
            for t in ts {
                if let inside = tracks[t].clips.first(where: { $0.start < start && $0.end > start }) {
                    _ = try split(inside.id, at: start)
                }
            }
            try rippleShift(tracks: Set(ts), from: start, by: duration)
        }
        var placed: [Clip] = []
        for (clip, t) in items {
            var clip = clip
            clip.start = start
            clip.duration = duration
            tracks[t].clips.append(clip)
            tracks[t].clips.sort { $0.start < $1.start }
            placed.append(clip)
        }
        return placed
    }

    /// Moves every clip that starts at or after `time` on these tracks by `delta` (later, or earlier when negative).
    /// The tracks of clips linked to the ones that move move along in the same way (as Premiere's sync lock), so
    /// linked clips stay together. Throws if one of those other tracks is locked or, moving earlier, has a clip in
    /// the way. Tracks in `seed` must have room already (the caller made it).
    mutating func rippleShift(tracks seed: Set<Int>, from time: Time, by delta: Time) throws {
        guard delta != .zero else { return }
        var all = seed, queue = Array(seed)
        // Sync-locked tracks move along with any ripple (a locked track stays where it is: the lock wins).
        var followers: Set<Int> = []
        if !seed.isEmpty {
            for (t, track) in tracks.enumerated() where track.syncLocked && !track.locked && !all.contains(t) {
                all.insert(t)
                queue.append(t)
                followers.insert(t)
            }
        }
        var groups: [UUID: Set<Int>] = [:]
        for (t, track) in tracks.enumerated() {
            for clip in track.clips { if let l = clip.linkID { groups[l, default: []].insert(t) } }
        }
        while let t = queue.popLast() {
            for clip in tracks[t].clips where clip.start >= time {
                guard let l = clip.linkID else { continue }
                for other in groups[l] ?? [] where !all.contains(other) {
                    all.insert(other)
                    queue.append(other)
                }
            }
        }
        // In track order, so the first problem found is the same every time.
        for t in all.subtracting(seed).sorted() {
            guard !tracks[t].locked else { throw EditError.trackLocked }
            if delta < .zero, tracks[t].clips.contains(where: { $0.start < time && $0.end > time + delta }) {
                throw followers.contains(t) ? EditError.syncLockedClipInTheWay : EditError.linkedClipInTheWay
            }
        }
        for t in all {
            for i in tracks[t].clips.indices where tracks[t].clips[i].start >= time { tracks[t].clips[i].start += delta }
        }
    }

    /// Does an edit on a copy and keeps it only if it doesn't throw.
    mutating func transact<T>(_ edit: (inout Project) throws -> T) rethrows -> T {
        var copy = self
        let result = try edit(&copy)
        self = copy
        return result
    }

    /// Puts a media file on a track as a new clip, using all of it. A video with sound put on a video track gets
    /// its sound as a clip of its own on an audio track, linked to the picture (unless `linkSound` is false): at
    /// the same place, on the first audio track that isn't locked and is free there (with `.ripple` or
    /// `.overwrite`: the first that isn't locked), else on a new one. A file with several sound tracks gets one
    /// linked sound clip per stream on as many audio tracks, or one that plays them all mixed, as `streams` says
    /// (nil: the project's `audioStreamLayout`; AudioStreams.swift); put on an audio track, its streams go on that
    /// track and the ones below it. Gives the clip put on `trackID`.
    @discardableResult
    public mutating func insert(media mediaID: UUID, inTrack trackID: UUID, at start: Time,
                                mode: PlaceMode = .nearestFree, linkSound: Bool = true,
                                streams: AudioStreamLayout? = nil) throws -> Clip {
        guard let item = mediaItem(mediaID) else { throw EditError.noSuchMedia }
        let t = try trackIndex(trackID)
        guard Project.fits(item, on: tracks[t].kind) else { throw EditError.wrongTrackKind }
        guard !tracks[t].locked else { throw EditError.trackLocked }
        try checkPlaceable(item)
        let length = item.hasNoLength ? Project.stillDuration : item.duration
        let duration = max(frame, settings.frameRate.floor(length))
        var clip = Clip(mediaID: mediaID, start: start, duration: duration)
        clip.transform.fit = settings.defaultFit
        if item.kind == .title {
            // A title placed again: the words and look of one already on the timeline.
            clip.title = tracks.lazy.flatMap(\.clips).first { $0.mediaID == mediaID }?.title ?? TitleContent(text: item.name)
            clip.graphic = placedGraphic(of: mediaID)
        }
        let layout = streams ?? settings.audioStreamLayout
        let manyStreams = item.audioStreamCount > 1
        guard linkSound, tracks[t].kind == .video, item.kind == .video || item.kind == .sequence, item.hasAudio else {
            // A picture playing its own sound, or sound alone kept in one clip: every stream, mixed.
            if manyStreams, tracks[t].kind == .video || layout == .merged || !linkSound {
                clip.audioStream = Clip.allAudioStreams
            } else if manyStreams {
                // Sound alone, one clip per stream, linked: on this track and the ones below it.
                clip.linkID = UUID()
                return try transact { p in
                    guard mode == .nearestFree else {
                        let all = p.streamSoundClips(clip, item: item, layout: .separate, first: t, freeOver: nil)
                        return try p.placeTogether(all, mode: mode)[0]
                    }
                    // The first stream finds its place; the others go where it went, on tracks free there.
                    let first = try p.placeTogether([(clip, t)], mode: mode)[0]
                    let rest = p.streamSoundClips(first, item: item, layout: .separate, first: t, freeOver: first.range)
                    _ = try p.placeTogether(Array(rest.dropFirst()), mode: .nearestFree)
                    return first
                }
            }
            return try transact { try $0.placeTogether([(clip, t)], mode: mode)[0] }
        }
        return try transact { p in
            let link = UUID()
            clip.linkID = link
            let sound = Clip(mediaID: mediaID, start: start, duration: duration, linkID: link)
            if mode == .nearestFree {
                // The picture finds its place first; the sound goes where it went.
                let picture = try p.placeTogether([(clip, t)], mode: mode)[0]
                var sound = sound
                sound.start = picture.start
                let sounds = p.streamSoundClips(sound, item: item, layout: layout, first: nil, freeOver: picture.range)
                _ = try p.placeTogether(sounds, mode: .nearestFree)
                return picture
            }
            let sounds = p.streamSoundClips(sound, item: item, layout: layout, first: nil, freeOver: nil)
            return try p.placeTogether([(clip, t)] + sounds, mode: mode)[0]
        }
    }

    /// The first audio track that isn't locked (and, given a range, has nothing in it), adding one if there is none.
    mutating func audioTrack(freeOver range: TimeRange?) -> Int {
        if let a = tracks.firstIndex(where: { track in
            track.kind == .audio && !track.locked && !(range.map { r in track.clips.contains { $0.range.overlaps(r) } } ?? false)
        }) { return a }
        let id = addTrack(.audio)   // after every other track: no index before it changes
        return tracks.firstIndex { $0.id == id } ?? tracks.count - 1
    }

    /// Puts a media file after the last clip of a track.
    @discardableResult
    public mutating func append(media mediaID: UUID, toTrack trackID: UUID, linkSound: Bool = true,
                                streams: AudioStreamLayout? = nil) throws -> Clip {
        let end = try tracks[trackIndex(trackID)].end
        return try insert(media: mediaID, inTrack: trackID, at: end, linkSound: linkSound, streams: streams)
    }

    /// Moves a clip to a time, on its own track or another of the same kind.
    @discardableResult
    /// Its linked clips move by the same time, each on its own track (only the clip asked for changes track), in
    /// the same mode; with `.nearestFree` to the nearest place free on all their tracks.
    public mutating func move(_ clipID: UUID, toTrack trackID: UUID, start: Time,
                              mode: PlaceMode = .nearestFree) throws -> Clip {
        let from = try located(clipID)
        let t = try trackIndex(trackID)
        guard tracks[t].kind == tracks[from.track].kind else { throw EditError.wrongTrackKind }
        guard !tracks[t].locked else { throw EditError.trackLocked }
        let group = try unlockedGroup(clipID)
        if group.dropFirst().contains(where: { $0.track == t }) { throw EditError.linkedClipInTheWay }
        return try transact { p in
            var items: [(clip: Clip, track: Int)] = group.map { (p.tracks[$0.track].clips[$0.clip], $0.track) }
            for (clip, track) in items { p.tracks[track].clips.removeAll { $0.id == clip.id } }
            items[0].track = t
            items[0].clip.start = start
            return try p.placeTogether(items, mode: mode)[0]
        }
    }

    /// A copy of a clip right after it on its track; what comes later on that track moves along. Its linked clips
    /// are copied too, and the copies are linked to each other.
    @discardableResult
    public mutating func duplicate(_ clipID: UUID) throws -> Clip {
        let group = try unlockedGroup(clipID)
        let link: UUID? = tracks[group[0].track].clips[group[0].clip].linkID == nil ? nil : UUID()
        return try transact { p in
            let items: [(clip: Clip, track: Int)] = group.map { at in
                var copy = p.tracks[at.track].clips[at.clip]
                copy.id = UUID()
                copy.renewEffectIDs()
                copy.start = copy.end
                copy.transitionIn = nil
                copy.linkID = link
                copy.groupID = nil   // a copy isn't in the original's group
                return (copy, at.track)
            }
            return try p.placeTogether(items, mode: .ripple)[0]
        }
    }

    /// Puts a video clip's sound on an audio track as a clip of its own, so it can be cut or moved apart from the
    /// picture, and silences the video clip. Uses the first audio track that is free there, else adds one. For a
    /// video whose sound is already a linked clip, it only unlinks them (and gives that sound clip).
    @discardableResult
    public mutating func detachAudio(_ clipID: UUID) throws -> Clip {
        let at = try located(clipID)
        guard tracks[at.track].kind == .video else { throw EditError.wrongTrackKind }
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        let clip = tracks[at.track].clips[at.clip]
        if let sound = linkedSound(of: clip) {
            try unlink(clipID)
            return self.clip(sound.id) ?? sound
        }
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
    /// Its linked clips go too (and, with `ripple`, their tracks close the gap as well).
    public mutating func remove(_ clipID: UUID, ripple: Bool = false) throws {
        let group = try unlockedGroup(clipID)
        let clip = tracks[group[0].track].clips[group[0].clip]
        let ids = Set(group.map { tracks[$0.track].clips[$0.clip].id })
        try transact { p in
            for t in Set(group.map(\.track)) { p.tracks[t].clips.removeAll { ids.contains($0.id) } }
            if ripple { try p.rippleShift(tracks: Set(group.map(\.track)), from: clip.end, by: .zero - clip.duration) }
        }
    }

    /// Cuts a clip in two at a timeline time. Gives the ids of both halves (the first keeps the clip's id).
    @discardableResult
    /// Its linked clips are cut at the same time; the right halves are linked to each other.
    public mutating func split(_ clipID: UUID, at time: Time) throws -> (left: UUID, right: UUID) {
        let group = try unlockedGroup(clipID)
        let cut = settings.frameRate.snap(time)
        for at in group {
            let clip = tracks[at.track].clips[at.clip]
            guard cut > clip.start, cut < clip.end else { throw EditError.outOfRange }
        }
        let link: UUID? = group.count > 1 ? UUID() : nil
        let ids = group.map { tracks[$0.track].clips[$0.clip].id }
        var halves: [(left: UUID, right: UUID)] = []
        for id in ids {
            guard let at = locate(id) else { continue }
            let clip = tracks[at.track].clips[at.clip]
            var left = clip, right = clip
            left.rewindow(from: .zero, to: cut - clip.start)
            left.duration = cut - clip.start
            left.fadeOut = .zero
            clampFades(&left)
            right.id = UUID()
            right.renewEffectIDs()
            right.rewindow(from: cut - clip.start, to: clip.duration)
            right.start = cut
            right.duration = clip.end - cut
            right.fadeIn = .zero
            right.transitionIn = nil
            right.linkID = link
            clampFades(&right)
            tracks[at.track].clips[at.clip] = left
            tracks[at.track].clips.insert(right, at: at.clip + 1)
            halves.append((left.id, right.id))
        }
        return halves[0]
    }

    /// Cuts every clip under a time (on tracks that aren't locked; a clip linked to one on a locked track isn't cut).
    public mutating func splitAll(at time: Time) {
        let cut = settings.frameRate.snap(time)
        for track in tracks where !track.locked {
            if let clip = track.clip(at: cut), clip.start < cut { _ = try? split(clip.id, at: cut) }
        }
    }

    /// Drags a clip's left edge. It stops at the clip before it, at the start of the media and one frame before its end.
    @discardableResult
    /// Its linked clips are trimmed the same way, so it also stops where any of them has to.
    public mutating func trimStart(_ clipID: UUID, to time: Time) throws -> Clip {
        let group = try unlockedGroup(clipID)
        var low = Time.zero
        for at in group {
            let clip = tracks[at.track].clips[at.clip]
            if at.clip > 0 { low = max(low, tracks[at.track].clips[at.clip - 1].end) }
            if let length = sourceLength(of: clip) {
                low = max(low, clip.start - Time(flicks: framesBefore(clip, mediaLength: length) * frame.flicks))
            }
        }
        let asked = tracks[group[0].track].clips[group[0].clip]
        let start = settings.frameRate.snap(time).clamped(low, asked.end - frame)
        for at in group {
            var clip = tracks[at.track].clips[at.clip]
            if sourceLength(of: clip) != nil { clip.rewindow(from: start - clip.start, to: clip.duration) }
            clip.duration = clip.end - start
            clip.start = start
            clampFades(&clip)
            tracks[at.track].clips[at.clip] = clip
        }
        return tracks[group[0].track].clips[group[0].clip]
    }

    /// Drags a clip's right edge. It stops at the end of the media and, unless `ripple` (later clips move along), at
    /// the next clip.
    @discardableResult
    /// Its linked clips are trimmed the same way (with `ripple`, their tracks move along too).
    public mutating func trimEnd(_ clipID: UUID, to time: Time, ripple: Bool = false) throws -> Clip {
        let group = try unlockedGroup(clipID)
        var high: Time?
        for at in group {
            let clip = tracks[at.track].clips[at.clip]
            if let length = sourceLength(of: clip) {
                let limit = clip.start + Time(flicks: framesAvailable(clip, mediaLength: length) * frame.flicks)
                high = min(high ?? limit, limit)
            }
            let next = at.clip + 1 < tracks[at.track].clips.count ? tracks[at.track].clips[at.clip + 1].start : nil
            if !ripple, let next { high = min(high ?? next, next) }
        }
        let asked = tracks[group[0].track].clips[group[0].clip]
        var end = max(settings.frameRate.snap(time), asked.start + frame)
        if let high { end = min(end, max(high, asked.start + frame)) }
        let oldEnd = asked.end
        return try transact { p in
            for at in group {
                var clip = p.tracks[at.track].clips[at.clip]
                clip.rewindow(from: .zero, to: end - clip.start)   // a reversed clip ends on another moment
                clip.duration = end - clip.start
                p.clampFades(&clip)
                p.tracks[at.track].clips[at.clip] = clip
            }
            if ripple { try p.rippleShift(tracks: Set(group.map(\.track)), from: oldEnd, by: end - oldEnd) }
            return p.tracks[group[0].track].clips[group[0].clip]
        }
    }

    /// Plays a clip faster or slower, keeping the same piece of the media. Later clips make room if it gets longer.
    @discardableResult
    /// Its linked clips get the same speed and length (a picture linked to it only the length).
    public mutating func setSpeed(_ clipID: UUID, _ speed: Double) throws -> Clip {
        let group = try unlockedGroup(clipID)
        var changed: [Clip?] = group.map { at in
            var clip = tracks[at.track].clips[at.clip]
            guard let length = sourceLength(of: clip) else { return nil }   // a picture has no speed
            let source = clip.sourceDuration
            clip.speedRamp = nil   // one steady speed again (see TimeRemap.swift)
            clip.speed = min(max(speed, Project.speedRange.lowerBound), Project.speedRange.upperBound)
            clip.duration = max(frame, settings.frameRate.snap(source.scaled(by: 1 / clip.speed)))
            // Rounding to whole frames must not make it play past the end of its media: a frame less, or (for a
            // clip already one frame long) not quite as fast.
            let left = length - clip.sourceStart
            let slack = Time(flicks: 64)
            if clip.sourceDuration > left + slack {
                clip.duration = Time(flicks: max(1, frames(in: left, speed: clip.speed)) * frame.flicks)
                if clip.sourceDuration > left + slack {
                    clip.speed = max(Project.speedRange.lowerBound, Double(left.flicks) / Double(clip.duration.flicks))
                }
            }
            return clip
        }
        // Linked clips keep one length: the shortest any of them can have (they play a touch less of their media).
        guard let duration = changed.compactMap({ $0?.duration }).min() else {
            return tracks[group[0].track].clips[group[0].clip]
        }
        for (i, at) in group.enumerated() {
            var clip = changed[i] ?? tracks[at.track].clips[at.clip]
            clip.duration = duration
            clampFades(&clip)
            changed[i] = clip
        }
        let oldEnd = tracks[group[0].track].clips[group[0].clip].end
        return try transact { p in
            var overlap = Time.zero
            for (i, at) in group.enumerated() {
                guard let clip = changed[i] else { continue }
                p.tracks[at.track].clips[at.clip] = clip
                if at.clip + 1 < p.tracks[at.track].clips.count {
                    overlap = max(overlap, clip.end - p.tracks[at.track].clips[at.clip + 1].start)
                }
            }
            // Later clips make room, on every track of the group by the same time.
            if overlap > .zero { try p.rippleShift(tracks: Set(group.map(\.track)), from: oldEnd, by: overlap) }
            return p.tracks[group[0].track].clips[group[0].clip]
        }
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
        clip.linkID = old.linkID   // links change through link and unlink
        clip.groupID = old.groupID   // groups change through group and ungroup
        // Time remapping goes through its own edits (TimeRemap.swift).
        clip.speedRamp = old.speedRamp; clip.reversed = old.reversed; clip.freeze = old.freeze
        clip.slowMotionQuality = old.slowMotionQuality
        clip.stabilization = old.stabilization   // through setStabilization
        clip.title = old.title == nil ? nil : clip.title?.clamped() ?? old.title
        clip.volume = clip.volume.isFinite ? min(max(clip.volume, 0), 4) : old.volume
        clip.opacity = clip.opacity.isFinite ? min(max(clip.opacity, 0), 1) : old.opacity
        clip.transform.scale = clip.transform.scale.isFinite ? min(max(clip.transform.scale, 0.01), 100) : old.transform.scale
        clip.color = clip.color.clamped()
        clampFades(&clip)
        tracks[at.track].clips[at.clip] = clip
    }

    // MARK: Snapping

    /// The times a dragged clip or edge can snap to: the start, every clip edge (but its own and its linked
    /// clips', which move with it) and e.g. the playhead.
    public func snapPoints(ignoring clipID: UUID? = nil, extra: [Time] = []) -> [Time] {
        var points: Set<Time> = [.zero]
        let link = clipID.flatMap { clip($0)?.linkID }
        for track in tracks {
            for clip in track.clips where clip.id != clipID && (link == nil || clip.linkID != link) {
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
                if item.kind == .video || item.kind == .audio || item.kind == .sequence, clip.sourceStart + clip.sourceDuration > item.duration + Time(flicks: 128) {
                    out.append("clip runs past its media on \(track.name)")
                }
                out += effectProblems(clip, on: track, seen: &effectsSeen)
                out += colorKeyframeProblems(clip, on: track)
                out += maskProblems(clip, on: track, seen: &masksSeen)
                out += audioEffectProblems(clip, on: track, seen: &effectsSeen)
                out += remapProblems(clip, mediaLength: item.kind == .video || item.kind == .audio || item.kind == .sequence
                                     ? item.duration : nil)
                out += analysisProblems(clip, on: track)
                out += audioStreamProblems(clip, item: item)
                cursor = clip.end
            }
        }
        out += linkProblems()
        out += mixerProblems()
        out += mixRoutingProblems()
        if markers != markers.sorted(by: { $0.time < $1.time }) { out.append("markers out of order") }
        out += nestedProblems()
        out += graphicProblems()
        out += panelProblems()
        return out
    }
}
