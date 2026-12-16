import Foundation

// Nested sequences (compound clips), as in Premiere.
//
// - A nested sequence is a timeline of its own (`Project.nested`), with its own tracks. The main timeline stays
//   `Project.tracks`, so older files and every edit work as before.
// - It is placed on a timeline through a media item of kind `.sequence` whose id is the nested sequence's id: to
//   the rest of the model a compound clip is a clip of media with a known length (`MediaItem.duration`, kept by
//   `refreshNestedMedia()` at least as long as the sequence and as every use of it). It is moved, trimmed, cut,
//   sped up and linked like a video clip. Picture-only selections on one lane can retain their own sound.
// - `nest(clipIDs:)` makes one from clips of the timeline, `unnest(_:)` puts them back.
// - Editing inside: `focused(on:)` gives a project whose `tracks` are the nested sequence's, on which every edit
//   works unchanged; `absorb(_:)` writes such a project back into the one it came from.
// - A sequence never holds itself, directly or through others (`checkPlaceable`, `problems()`).
// - Playing: `flattenedForPlayback()` (the media of every compound clip, for the composition's tracks) and
//   `RenderPlan.videoSegments` (a compound clip's layer holds its content's layers, `RenderSegment.Layer.nested`).

/// A timeline of its own, placed on another timeline as a compound clip.
public struct NestedSequence: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var name: String
    /// Video tracks first, the lowest layer first, then audio tracks (as `Project.tracks`).
    public var tracks: [Track]
    /// Set for a multicam source: which tracks are its angles (Multicam.swift).
    public var multicam: MulticamInfo?

    public init(id: UUID = UUID(), name: String, tracks: [Track], multicam: MulticamInfo? = nil) {
        self.id = id; self.name = name; self.tracks = tracks; self.multicam = multicam
    }

    public var duration: Time { tracks.map(\.end).max() ?? .zero }
}

public enum NestError: Error, Equatable {
    /// `nest` was given no clip that exists.
    case nothingToNest
    /// `unnest` (or a multicam call) was given a clip that isn't a compound clip.
    case notACompoundClip
    /// The sequence would end up inside itself.
    case wouldContainItself
    /// `unnest` needs a compound clip at normal speed, without a ramp, reverse or freeze frame.
    case notSimple
    case noSuchSequence
}

extension Project {
    // MARK: Looking up

    public func nestedSequence(_ id: UUID) -> NestedSequence? { nested.first { $0.id == id } }

    /// A nested sequence's tracks as they are now (for the sequence being edited, `tracks`).
    public func sequenceTracks(_ id: UUID) -> [Track]? {
        if id == focusedSequence { return tracks }
        return nestedSequence(id)?.tracks
    }

    /// Whether a clip is a compound clip (its media is a nested sequence).
    public func isCompoundClip(_ clip: Clip) -> Bool { mediaItem(clip.mediaID)?.kind == .sequence }

    /// Whether `outer` holds `inner` (directly, or through compound clips of other sequences).
    public func sequence(_ outer: UUID, contains inner: UUID) -> Bool {
        var seen = Set<UUID>(), queue = [outer]
        while let s = queue.popLast() {
            guard seen.insert(s).inserted, let ts = sequenceTracks(s) else { continue }
            for track in ts {
                for clip in track.clips where mediaItem(clip.mediaID)?.kind == .sequence {
                    if clip.mediaID == inner { return true }
                    queue.append(clip.mediaID)
                }
            }
        }
        return false
    }

    /// Throws when a media item can't go on the timeline being edited: a nested sequence that is, or holds, that
    /// timeline; or one with nothing in it.
    func checkPlaceable(_ item: MediaItem) throws {
        guard item.kind == .sequence else { return }
        guard nestedSequence(item.id) != nil else { throw NestError.noSuchSequence }
        if let open = focusedSequence, item.id == open || sequence(item.id, contains: open) {
            throw NestError.wouldContainItself
        }
        guard item.duration >= frame else { throw EditError.outOfRange }
    }

    // MARK: Keeping the media items right

    /// Brings every nested sequence's media item in line with it: its length (that of the sequence, or the
    /// furthest any compound clip plays, whichever is longer, so a sequence shortened inside leaves its compound
    /// clips as they were, showing nothing past its end), whether it has sound, and the project's size.
    public mutating func refreshNestedMedia() {
        var used: [UUID: Time] = [:]
        // Used as sound (on an audio track): it keeps having sound, silent or not, so the clip stays where it is.
        var heard = Set<UUID>()
        var timelines = [tracks]
        for seq in nested where seq.id != focusedSequence { timelines.append(seq.tracks) }
        for ts in timelines {
            for track in ts {
                for clip in track.clips {
                    if track.kind == .audio { heard.insert(clip.mediaID) }
                    let end = clip.sourceStart + clip.sourceDuration
                    used[clip.mediaID] = max(used[clip.mediaID] ?? .zero, end)
                }
            }
        }
        // An angle whose track was taken out (editing inside) has none.
        for i in nested.indices where nested[i].multicam != nil {
            let ids = Set(sequenceTracks(nested[i].id)?.map(\.id) ?? [])
            for a in nested[i].multicam!.angles.indices {
                if let v = nested[i].multicam!.angles[a].videoTrackID, !ids.contains(v) { nested[i].multicam!.angles[a].videoTrackID = nil }
                if let s = nested[i].multicam!.angles[a].audioTrackID, !ids.contains(s) { nested[i].multicam!.angles[a].audioTrackID = nil }
            }
        }
        // Twice: a sequence's sound can come from a compound clip of another one.
        for _ in 0..<2 {
            for seq in nested {
                guard let m = media.firstIndex(where: { $0.id == seq.id }), let ts = sequenceTracks(seq.id) else { continue }
                let length = ts.map(\.end).max() ?? .zero
                media[m].duration = max(length, settings.frameRate.ceil(used[seq.id] ?? .zero))
                // Once with sound, always: clips of it may have sound settings (audio effects, a sound clip).
                media[m].hasAudio = media[m].hasAudio || heard.contains(seq.id) || ts.contains { track in
                    track.clips.contains { track.kind == .audio || hasSound($0) }
                }
                media[m].width = settings.width
                media[m].height = settings.height
                media[m].frameRate = settings.frameRate
            }
        }
    }

    // MARK: Editing inside

    /// The project with a nested sequence as its timeline: `tracks` are that sequence's, and every edit works on
    /// them. nil when there is no such sequence, or when this project is already such a view (focus the project
    /// it came from). Put it back with `absorb(_:)`.
    public func focused(on id: UUID) -> Project? {
        guard focusedSequence == nil, let seq = nestedSequence(id) else { return nil }
        var p = self
        p.tracks = seq.tracks
        p.focusedSequence = id
        return p
    }

    /// Takes back a view made by `focused(on:)` (and edited): its sequence's tracks, and everything else it
    /// changed (media, markers, other sequences), with the main timeline kept.
    public mutating func absorb(_ view: Project) {
        guard focusedSequence == nil, let id = view.focusedSequence,
              let i = view.nested.firstIndex(where: { $0.id == id }) else { return }
        var out = view
        out.tracks = tracks
        out.nested[i].tracks = view.tracks
        out.focusedSequence = nil
        out.refreshNestedMedia()
        self = out
    }

    // MARK: Nest and unnest

    /// Turns clips into one compound clip: their linked clips come along, each track they are on becomes a track
    /// of a new nested sequence (in the same order, with the same names), and they keep their places relative to
    /// the earliest of them. The compound clip covers them all, on the lowest of their video tracks that is free
    /// there (another video track, or a new one, otherwise). A single unpaired video lane keeps its sound on that
    /// lane when free. Other mixes use a sound clip on an audio track, linked to the picture when there is one.
    /// Gives the compound clip's id (the picture's, when there is one).
    @discardableResult
    public mutating func nest(clipIDs: [UUID], name: String? = nil) throws -> UUID {
        try transact { p in try p.nestNow(clipIDs, name: name) }
    }

    private mutating func nestNow(_ clipIDs: [UUID], name: String?) throws -> UUID {
        var chosen = Set<UUID>()
        for id in clipIDs where locate(id) != nil {
            for at in try unlockedGroup(id) { chosen.insert(tracks[at.track].clips[at.clip].id) }
        }
        guard !chosen.isEmpty else { throw NestError.nothingToNest }
        let all = tracks.flatMap(\.clips).filter { chosen.contains($0.id) }
        let start = all.map(\.start).min()!, end = all.map(\.end).max()!
        let range = TimeRange(start: start, end: end)

        let sequenceID = UUID()
        var inner: [Track] = []
        var soundInputs: [(inner: Int, source: Int)] = []
        let soundLinks = Self.audioOwners(in: tracks)
        var videoFrom: [UUID] = [], audioFrom: [UUID] = []
        for t in tracks.indices {
            let picked = tracks[t].clips.enumerated().filter { chosen.contains($0.element.id) }
            guard !picked.isEmpty else { continue }
            var clips: [Clip] = []
            for (i, clip) in picked {
                var moved = clip
                moved.start -= start
                // Groups end at the sequence's edge: inside, the clips are no group (Groups.swift).
                moved.groupID = nil
                // A transition only from a clip that comes along.
                if i == 0 || !chosen.contains(tracks[t].clips[i - 1].id) { moved.transitionIn = nil }
                clips.append(moved)
            }
            let carriesAudio = tracks[t].kind == .audio || clips.contains { clip in
                self.hasSound(clip) && SoundPartner(clip).map(soundLinks.contains) != true
            }
            if carriesAudio { soundInputs.append((inner.count, t)) }
            // Return each channel to its own mixer strip on Unnest, even
            // when the common host had to be on a different free lane.
            inner.append(Track(id: .derived(sequenceID, tracks[t].id),
                               kind: tracks[t].kind, name: tracks[t].name, clips: clips,
                               muted: tracks[t].muted, hidden: tracks[t].hidden))
            if tracks[t].kind == .video { videoFrom.append(tracks[t].id) } else { audioFrom.append(tracks[t].id) }
            tracks[t].clips.removeAll { chosen.contains($0.id) }
        }
        // A group whose other clips went into the sequence is one clip: no group any more.
        pruneGroups()

        let seq = NestedSequence(id: sequenceID, name: name ?? "Nested sequence \(nested.count + 1)", tracks: inner)
        nested.append(seq)
        media.append(MediaItem(id: seq.id, name: seq.name, kind: .sequence, fileName: "", duration: seq.duration,
                               width: settings.width, height: settings.height, frameRate: settings.frameRate))
        refreshNestedMedia()
        let hasSound = mediaItem(seq.id)?.hasAudio ?? false

        // A picture with its own audio keeps the original lane's mix. Moving
        // it to an unrelated free microphone lane can unmute that recording
        // or lose its fader, effects and sends.
        let keepOnPicture = audioFrom.isEmpty && videoFrom.count == 1 &&
            tracks.contains { $0.id == videoFrom[0] && !$0.clips.contains { $0.range.overlaps(range) } }
        let separateSound = hasSound && !keepOnPicture
        let link: UUID? = !videoFrom.isEmpty && separateSound ? UUID() : nil
        // A newly inserted picture track could shift the sound lane indices.
        var audio: UUID?
        if separateSound {
            let lane = compoundSoundLane(over: range, inputs: soundInputs, preferring: audioFrom)
            audio = placeCompound(seq.id, range: range, on: lane, link: link)
        }
        if !videoFrom.isEmpty {
            // A hidden camera may supply just the microphone. Choosing it
            // as host would hide every visible angle in the selection.
            let visible = inner.contains { $0.kind == .video && !$0.hidden }
            let avoid = Set(tracks.lazy.filter { visible && $0.hidden }.map(\.id))
            let lane = freeTrack(.video, over: [range], preferring: videoFrom, avoiding: avoid)
            return placeCompound(seq.id, range: range, on: lane, link: link)
        }
        guard let audio else { throw NestError.nothingToNest }
        return audio
    }

    /// Keep a common control on its original lane when it applies to the
    /// entire selection. Otherwise put the mix on a neutral host and keep
    /// each source fader inside. Leave unrelated clips and controls alone.
    private mutating func compoundSoundLane(over range: TimeRange, inputs: [(inner: Int, source: Int)],
                                            preferring: [UUID]) -> Int {
        let lanes = inputs.map { tracks[$0.source] }
        let originals = Set(lanes.map(\.id))
        let solo = lanes.contains(where: \.solo)
        let allMuted = lanes.allSatisfy(\.muted)
        let sameLevel = lanes.allSatisfy { $0.volume == lanes.first?.volume }
        let samePan = lanes.allSatisfy { $0.pan == lanes.first?.pan }
        let routed = lanes.contains { mixStore?.track($0.id)?.isDefault == false }
        var avoid = Set<UUID>()
        for t in tracks where t.kind == .audio {
            let original = originals.contains(t.id)
            // A send or effect belongs only to its own microphone. A common
            // fader would also attenuate a channel's pre-fader send.
            let keepStrip = original && (!routed || lanes.count == 1)
            let canUse = t.solo == solo && (!t.muted || allMuted) &&
                (t.volume == 1 || (keepStrip && sameLevel)) &&
                (t.pan == 0 || (keepStrip && samePan)) &&
                (keepStrip || mixStore?.track(t.id)?.isDefault != false)
            if !canUse { avoid.insert(t.id) }
        }
        let oldCount = tracks.count
        let t = freeTrack(.audio, over: [range], preferring: preferring, avoiding: avoid)
        if t >= oldCount { tracks[t].solo = solo }
        let seq = nested.count - 1
        for entry in inputs {
            let source = tracks[entry.source]
            nested[seq].tracks[entry.inner].volume = tracks[t].volume == 1 ? source.volume : 1
            nested[seq].tracks[entry.inner].pan = tracks[t].pan == 0 ? source.pan : 0
            nested[seq].tracks[entry.inner].solo = inputs.count > 1 && source.solo
            if source.id != tracks[t].id {
                copyStrip(from: source.id, to: nested[seq].tracks[entry.inner].id, origin: range.start)
            }
        }
        return t
    }

    private mutating func placeCompound(_ seqID: UUID, range: TimeRange, on t: Int, link: UUID?) -> UUID {
        var clip = Clip(mediaID: seqID, start: range.start, duration: range.duration, linkID: link)
        // The nested sequence's picture is the frame's size already.
        clip.transform.fit = .fit
        tracks[t].clips.append(clip)
        tracks[t].clips.sort { $0.start < $1.start }
        return clip.id
    }

    /// An unlocked track of a kind with nothing in these ranges (`preferring` first, in that order, then the
    /// others from the lowest), adding one if there is none.
    mutating func freeTrack(_ kind: TrackKind, over ranges: [TimeRange], preferring: [UUID], avoiding: Set<UUID>) -> Int {
        let order = preferring + tracks.filter { $0.kind == kind }.map(\.id).filter { !preferring.contains($0) }
        for id in order where !avoiding.contains(id) {
            guard let t = tracks.firstIndex(where: { $0.id == id }), tracks[t].kind == kind, !tracks[t].locked else { continue }
            if !tracks[t].clips.contains(where: { c in ranges.contains { c.range.overlaps($0) } }) { return t }
        }
        let id = addTrack(kind)
        return tracks.firstIndex { $0.id == id }!
    }

    /// Puts a compound clip's content back on the timeline in its place (the clip and its linked sound clip go):
    /// only the part it shows, each nested track on a track of its kind that is free there (the compound clip's
    /// own track first, then the ones above it, else a new one). The clips get new ids, so a sequence can be
    /// unnested more than once. The nested sequence stays in the project (like a sequence in Premiere's bin).
    /// Needs a compound clip at normal speed without a ramp, reverse or freeze frame (`NestError.notSimple`).
    /// Leaves the placement intact if its routing needs two serial strips (`NestedMixConflict`).
    /// Gives the ids of the clips put back.
    @discardableResult
    public mutating func unnest(_ clipID: UUID) throws -> [UUID] {
        try transact { p in try p.unnestNow(clipID) }
    }

    private mutating func unnestNow(_ clipID: UUID) throws -> [UUID] {
        let group = try unlockedGroup(clipID)
        let first = tracks[group[0].track].clips[group[0].clip]
        guard isCompoundClip(first) else { throw NestError.notACompoundClip }
        guard first.speed == 1, !first.isRemapped else { throw NestError.notSimple }
        let members = group.map { (track: tracks[$0.track], clip: tracks[$0.track].clips[$0.clip]) }
            .filter { $0.clip.mediaID == first.mediaID }
        let picture = members.first { $0.track.kind == .video }
        let sound = members.first { $0.track.kind == .audio }
        guard members.count == (picture == nil ? 0 : 1) + (sound == nil ? 0 : 1),
              let host = sound ?? picture else { throw NestedMixConflict() }
        // A detached picture has been muted by unlink or a J/L trim.
        // Reopening its sound here would duplicate the independent clip.
        let wantSound = sound != nil || (!host.clip.muted && playsOwnSound(host.clip))
        let content = contentTracks(of: first, picture: true, sound: wantSound, ids: .fresh)
        let links = Self.audioOwners(in: content.filter(\.kept).map(\.track))
        guard let inner = sequenceTracks(first.mediaID) else { throw NestError.noSuchSequence }
        let localSolo = inner.contains(where: \.solo)

        let ids = Set(members.map(\.clip.id))
        for t in tracks.indices { tracks[t].clips.removeAll { ids.contains($0.id) } }

        var original: [UUID: UUID] = [:]
        for track in tracks { original[.derived(first.mediaID, track.id)] = track.id }
        var used = Set<UUID>(), placed: [UUID] = []
        for (index, entry) in content.enumerated() where entry.kept && !entry.track.clips.isEmpty {
            let track = entry.track
            let video = track.kind == .video
            func ownsSound(_ clip: Clip) -> Bool {
                hasSound(clip) && (!video || SoundPartner(clip).map(links.contains) != true)
            }
            let carriesAudio = !video || track.clips.contains(where: ownsSound)
            // An unpaired video inside an audio-only placement can be its
            // only microphone. Keep the whole lane for any transitions.
            if video, picture == nil, !carriesAudio { continue }
            let activeSound = carriesAudio && wantSound && host.clip.isEnabled
            let active = (video && picture?.clip.isEnabled == true) || activeSound
            let hidden = video && (track.hidden || picture?.track.hidden != false ||
                                    (activeSound && picture?.clip.isEnabled == false))
            let strip = carriesAudio && wantSound
                ? try restoredMix(source: inner[index], placement: host.clip, on: host.track, localSolo: localSolo)
                : nil
            let home = track.kind == .video ? picture?.track.id : sound?.track.id
            let same = tracks.filter { $0.kind == track.kind }.map(\.id)
            let from = home.flatMap { same.firstIndex(of: $0) } ?? 0
            var preferred = Array(same.dropFirst(from))
            if let source = original[inner[index].id] {
                preferred.removeAll { $0 == source }
                preferred.insert(source, at: 0)
            }
            let t = restoredLane(for: track, mix: strip, hidden: hidden, preferring: preferred, avoiding: used)
            used.insert(tracks[t].id)
            for var clip in track.clips {
                if !active { clip.isEnabled = false }
                if ownsSound(clip) {
                    if !wantSound || host.clip.muted || (!host.clip.isEnabled && active) { clip.muted = true }
                    guard Mixer.volumeRange.contains(clip.volume * host.clip.volume) else { throw NestedMixConflict() }
                    clip.volume *= host.clip.volume
                }
                clampFades(&clip)
                clip.groupID = nil
                tracks[t].clips.append(clip)
                placed.append(clip.id)
            }
            tracks[t].clips.sort { $0.start < $1.start }
        }
        // A link group the window cut down to one clip (its partner was on a track left out) is no group.
        var count: [UUID: Int] = [:]
        for track in tracks { for clip in track.clips { if let l = clip.linkID { count[l, default: 0] += 1 } } }
        for t in tracks.indices {
            for c in tracks[t].clips.indices {
                if let l = tracks[t].clips[c].linkID, count[l] == 1 { tracks[t].clips[c].linkID = nil }
            }
        }
        refreshNestedMedia()
        return placed
    }

    // MARK: A compound clip's content

    enum ContentIDs { case derived, fresh }

    private static func audioOwners(in tracks: [Track]) -> Set<SoundPartner> {
        var links = Set<SoundPartner>()
        for track in tracks where track.kind == .audio {
            for clip in track.clips {
                if let owner = SoundPartner(clip) { links.insert(owner) }
            }
        }
        return links
    }

    /// A compound clip's nested tracks, with the part it shows moved into this timeline's time (at its speed; a
    /// ramp counts as its average speed, and reverse and freeze frames are not applied inside), each with
    /// whether it is played here (`kept`: false for a multicam angle that isn't shown or heard, a picture track
    /// when `picture` is false, a sound track when `sound` is false). `ids`: derived from the compound clip's
    /// (the same every time, for playing) or new ones (for `unnest`).
    func contentTracks(of compound: Clip, picture: Bool, sound: Bool, ids: ContentIDs,
                       suppressLinkedSound: Bool = false) -> [(track: Track, kept: Bool)] {
        guard let inner = sequenceTracks(compound.mediaID) else { return [] }
        let multicam = nestedSequence(compound.mediaID)?.multicam
        let a = compound.sourceStart, b = compound.sourceStart + compound.sourceDuration
        guard b > a, compound.duration > .zero else { return [] }
        let speed = compound.isRemapped ? Double(b.flicks - a.flicks) / Double(compound.duration.flicks) : compound.speed
        // A linked sound still owns the recording when its track is muted,
        // disabled, on another camera angle or outside this trimmed window.
        // Resolve ownership before cutting and dropping those tracks.
        let owned = suppressLinkedSound || ids == .fresh ? Self.audioOwners(in: inner) : []
        var pairedPictures = Set<UUID>()
        let localSolo = suppressLinkedSound && inner.contains(where: \.solo)
        var renamedLinks: [UUID: UUID] = [:]
        func newID(_ old: UUID) -> UUID {
            ids == .derived ? UUID.derived(compound.id, old) : UUID()
        }
        func scale(_ t: Time) -> Time { speed == 1 ? t : t.scaled(by: 1 / speed) }

        var out: [(track: Track, kept: Bool)] = []
        for track in inner {
            var clips: [Clip] = []
            for clip in track.clips where clip.end > a && clip.start < b {
                var c = clip
                if c.start < a {
                    c.rewindow(from: a - c.start, to: c.duration)
                    c.duration = c.end - a
                    c.start = a
                    c.fadeIn = .zero
                    c.transitionIn = nil
                }
                if c.end > b {
                    c.rewindow(from: .zero, to: b - c.start)
                    c.duration = b - c.start
                    c.fadeOut = .zero
                }
                c.fadeIn = min(c.fadeIn, c.duration)
                c.fadeOut = min(c.fadeOut, c.duration - c.fadeIn)
                c.start = compound.start + scale(c.start - a)
                if speed != 1 {
                    c.duration = scale(c.duration)
                    c.fadeIn = scale(c.fadeIn)
                    c.fadeOut = scale(c.fadeOut)
                    c.speed *= speed
                    if var keys = c.speedRamp {
                        for i in keys.indices { keys[i].time = scale(keys[i].time); keys[i].speed *= speed }
                        c.speedRamp = keys
                    }
                    if let tr = c.transitionIn { c.transitionIn?.duration = scale(tr.duration) }
                }
                c.id = newID(clip.id)
                if ids == .fresh { c.renewEffectIDs() }
                if let l = clip.linkID {
                    if track.kind == .video, SoundPartner(clip).map(owned.contains) == true {
                        if ids == .fresh { pairedPictures.insert(c.id) } else { c.muted = true }
                    }
                    if renamedLinks[l] == nil { renamedLinks[l] = newID(l) }
                    c.linkID = renamedLinks[l]
                }
                clips.append(c)
            }
            var kept = track.kind == .video ? picture : sound
            if let multicam { kept = kept && multicam.plays(track, angle: compound.multicamAngle ?? 0) }
            var copy = Track(id: newID(track.id), kind: track.kind, name: track.name, clips: clips,
                             muted: track.muted, hidden: track.hidden)
            copy.volume = track.volume; copy.pan = track.pan
            if localSolo && !track.solo && !hasSoloBus(on: track.id) { copy.muted = true }
            out.append((copy, kept))
        }
        // Keep the original mute flag on complete links. When a multicam
        // choice or a detached picture left its sound behind, don't let
        // the picture fall back to the first stream of the recording.
        if !pairedPictures.isEmpty {
            let owners = Self.audioOwners(in: out.filter(\.kept).map(\.track))
            for i in out.indices where out[i].track.kind == .video {
                for j in out[i].track.clips.indices {
                    let c = out[i].track.clips[j]
                    if pairedPictures.contains(c.id), let key = SoundPartner(c), !owners.contains(key) {
                        out[i].track.clips[j].muted = true
                    }
                }
            }
        }
        return out
    }

    /// The content of a compound clip as it plays on a track (picture on a video track, unless hidden; sound on
    /// an audio track, or on a video track when no linked sound clip plays it), moved into this timeline's time:
    /// tracks left out are hidden and muted. Its clips' ids are derived from the compound clip's, the same each
    /// time, so they match the layers of `RenderPlan.videoSegments`.
    public func expandedTracks(of compound: Clip, on track: Track, among timeline: [Track]) -> [Track] {
        guard compound.isEnabled else { return [] }
        let soundLinked = track.kind == .video && compound.linkID != nil && timeline.contains { t in
            t.kind == .audio && t.clips.contains { $0.linkID == compound.linkID && $0.mediaID == compound.mediaID }
        }
        let picture = track.kind == .video && !track.hidden
        let sound = (track.kind == .audio || !soundLinked) && !track.muted && !compound.muted
        guard picture || sound else { return [] }
        // The compound's picture and sound can be on different hosts. Inner
        // clips get different IDs on each host. Resolve the sound here so
        // the flattened picture cannot supply a second copy by accident.
        return contentTracks(of: compound, picture: picture || sound, sound: sound, ids: .derived,
                             suppressLinkedSound: sound).compactMap { entry in
            var t = entry.track
            guard entry.kept else { return nil }
            if t.kind == .video {
                if !sound { t.muted = true }
                if !picture { t.hidden = true }
                // A hidden picture may still carry an unpaired microphone.
                // Route it through the sound host's fader, mute and sends.
                // A muted neighbour or title can still define the other
                // side of an audible crossfade. Keep the whole lane together.
                if t.hidden, !t.clips.contains(where: { !$0.muted && $0.isEnabled && hasSound($0) }) { return nil }
            }
            // Neither seen nor heard here: no track for it.
            if t.muted, t.kind == .audio || t.hidden { return nil }
            if compound.volume != 1 {
                for i in t.clips.indices { t.clips[i].volume *= compound.volume }
            }
            // The mixer (Mixer.swift): heard through the compound clip's track, its fader, pan and solo.
            t.volume = min(t.volume * track.volume, Mixer.volumeRange.upperBound)
            if t.pan == 0 { t.pan = track.pan }
            t.solo = track.solo
            return t
        }
    }

    /// The project with the content of every compound clip (nested ones too) added as tracks of its own, after
    /// the timeline's video and audio tracks: what the composition's media tracks are built from. Compound
    /// clips stay where they are (they have no media of their own). The picture is drawn from
    /// `RenderPlan.videoSegments`, whose compound layers hold the same clips.
    public func flattenedForPlayback() -> Project { flattenedForPlaybackWithCompounds().silencingDisabledClips() }

    private func flattenedForPlaybackWithCompounds() -> Project {
        guard tracks.contains(where: { $0.clips.contains(where: isCompoundClip) }) else { return self }
        var video: [Track] = [], audio: [Track] = []
        var hosts: [(child: UUID, host: UUID)] = []
        var strips: [UUID: NestedMixStrip] = [:]
        func walk(_ timeline: [Track], depth: Int) {
            guard depth < 32 else { return }   // a cycle (never made by the edits) can't hang playing
            for track in timeline {
                for clip in track.clips where isCompoundClip(clip) {
                    let inner = expandedTracks(of: clip, on: track, among: timeline)
                    for t in inner { if t.kind == .video { video.append(t) } else { audio.append(t) } }
                    if !inner.isEmpty, let source = sequenceTracks(clip.mediaID) {
                        let solo = source.contains(where: \.solo)
                        for item in source {
                            let id = UUID.derived(clip.id, item.id)
                            if let strip = nestedStrip(item, placedBy: clip, requireSoloBus: solo && !item.solo) {
                                strips[id] = strip
                            }
                        }
                    }
                    hosts += inner.map { ($0.id, track.id) }   // routing and effects of the host (MixRouting.swift)
                    walk(inner, depth: depth + 1)
                }
            }
        }
        walk(tracks, depth: 0)
        var out = self
        let firstAudio = out.tracks.firstIndex { $0.kind == .audio } ?? out.tracks.count
        out.tracks.insert(contentsOf: video, at: firstAudio)
        out.tracks.append(contentsOf: audio)
        out.inheritMix(hosts, strips: strips)
        return out
    }

    // MARK: Checking

    func nestedProblems() -> [String] {
        // A view `problems()` made of one nested sequence (below) has none of its own to check.
        if focusedSequence != nil, nested.isEmpty { return [] }
        var out: [String] = []
        var ids = Set<UUID>()
        var clipIDs = Set(tracks.flatMap(\.clips).map(\.id))
        for seq in nested {
            if !ids.insert(seq.id).inserted { out.append("nested sequence id used twice") }
            guard let item = mediaItem(seq.id), item.kind == .sequence else {
                out.append("nested sequence \(seq.name) without its media item")
                continue
            }
            if sequence(seq.id, contains: seq.id) { out.append("nested sequence \(seq.name) holds itself") }
            guard seq.id != focusedSequence else { continue }
            if item.duration < seq.duration { out.append("nested sequence \(seq.name) longer than its media item") }
            for clip in seq.tracks.flatMap(\.clips) where !clipIDs.insert(clip.id).inserted {
                out.append("clip id used in two timelines")
            }
            var view = self
            view.tracks = seq.tracks
            view.nested = []
            view.focusedSequence = seq.id
            view.markers = []
            out += view.problems().map { "in \(seq.name): \($0)" }
        }
        for item in media where item.kind == .sequence && nestedSequence(item.id) == nil {
            out.append("sequence media without its nested sequence")
        }
        out += multicamProblems()
        return out
    }
}

extension UUID {
    /// An id made from two others, the same every time (for the clips of a compound clip's content).
    static func derived(_ a: UUID, _ b: UUID) -> UUID {
        var h1: UInt64 = 0xcbf2_9ce4_8422_2325, h2: UInt64 = 0x8422_2325_cbf2_9ce4
        func mix(_ u: UUID) {
            withUnsafeBytes(of: u.uuid) { bytes in
                for byte in bytes {
                    h1 = (h1 ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
                    h2 = (h2 ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 ^ (h1 >> 29)
                }
            }
        }
        mix(a); mix(b)
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 { bytes[i] = UInt8(truncatingIfNeeded: h1 >> (8 * UInt64(i))) }
        for i in 0..<8 { bytes[8 + i] = UInt8(truncatingIfNeeded: h2 >> (8 * UInt64(i))) }
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

// MARK: Sequences of their own

extension Project {
    private mutating func addSequence(_ seq: NestedSequence) -> UUID {
        media.append(MediaItem(id: seq.id, name: seq.name, kind: .sequence, fileName: "", duration: seq.duration,
                               width: settings.width, height: settings.height, frameRate: settings.frameRate))
        nested.append(seq)
        refreshNestedMedia()
        return seq.id
    }

    /// A new, empty sequence (one video and one audio track), as Premiere's New Sequence: a nested sequence that
    /// isn't in any timeline yet, to open on its own tab and to edit into others. An empty name gives "Sequence N".
    /// Gives its id (also its media item's). (The Windows app had it first: Windows/core/src/nesting.rs.)
    @discardableResult
    public mutating func newSequence(name: String = "") throws -> UUID {
        guard focusedSequence == nil else { throw NestError.noSuchSequence }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let seq = NestedSequence(name: trimmed.isEmpty ? "Sequence \(nested.count + 1)" : trimmed,
                                 tracks: [Track(kind: .video, name: "V1"), Track(kind: .audio, name: "A1")])
        return addSequence(seq)
    }

    /// A copy of a sequence, named "… copy", with new tracks and clips (linked and grouped clips stay together
    /// among themselves). A multicam source's copy is a plain sequence. Gives the copy's id.
    @discardableResult
    public mutating func duplicateSequence(_ id: UUID) throws -> UUID {
        guard focusedSequence == nil else { throw NestError.noSuchSequence }
        guard let original = nestedSequence(id) else { throw NestError.noSuchSequence }
        var links: [UUID: UUID] = [:], groups: [UUID: UUID] = [:]
        func fresh(_ old: UUID?, _ table: inout [UUID: UUID]) -> UUID? {
            guard let old else { return nil }
            if let new = table[old] { return new }
            let new = UUID()
            table[old] = new
            return new
        }
        var tracks: [Track] = []
        for t in original.tracks {
            var copy = Track(kind: t.kind, name: t.name, muted: t.muted, hidden: t.hidden, locked: t.locked)
            copy.volume = t.volume; copy.pan = t.pan; copy.solo = t.solo
            copyStrip(from: t.id, to: copy.id, origin: .zero)
            for var clip in t.clips {
                clip.id = UUID()
                clip.linkID = fresh(clip.linkID, &links)
                clip.groupID = fresh(clip.groupID, &groups)
                copy.clips.append(clip)
            }
            tracks.append(copy)
        }
        return addSequence(NestedSequence(name: "\(original.name) copy", tracks: tracks))
    }
}
