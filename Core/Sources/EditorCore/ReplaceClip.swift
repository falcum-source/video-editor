import Foundation

// Replace with clip (as in Premiere): a clip on the timeline shows another media item instead, keeping its place,
// length, effects, transform, keyframes, masks, colour, speed and fades. Its linked sound follows (when the new
// media has sound), so picture and sound stay in sync. "Replace everywhere" does it to every use of a media item.
//
// - Where in the new media it starts (`ReplaceAlignment`): from its source in mark (Premiere's "from Source
//   Monitor"), at the same media time as before (a re-export or another camera's take), or so one frame of it
//   lands on one time of the timeline (Premiere's "Match Frame": the source viewer's playhead on the timeline's).
// - The clip keeps its length, so the new media must be long enough for it at the clip's speed (`noRoom`). A
//   start that would run past the end of the new media is moved earlier until it fits.
// - Keyframes are kept in the media's time (see docs), so they move with the new start: each stays at the same
//   place in the clip.
// - A picture (no length of its own) plays at normal speed, from its start, without a ramp or reverse.
// - Stabilisation was worked out for the old picture: it is taken off. Tracked masks keep their keyframes.
// - Titles and adjustment layers can neither be replaced nor go in another clip's place (`wrongTrackKind`).

/// Where a replacing media item starts playing in a clip.
public enum ReplaceAlignment: Hashable, Sendable {
    /// From the new media's source in mark (its start when unmarked).
    case sourceIn
    /// The same media time the clip plays now (for another version of the same recording).
    case sameSourceTime
    /// The new media's frame at `sourceTime` shows at timeline time `timelineTime` (the source viewer's playhead
    /// and the timeline's playhead: Premiere's "Match Frame"). A time outside the clip counts as its nearer end.
    case match(sourceTime: Time, timelineTime: Time)
}

/// What `replaceMediaEverywhere` did.
public struct ReplaceReport: Hashable, Sendable {
    /// The clips that show the new media now.
    public var replaced: [UUID] = []
    /// Clips left as they were: on a locked track, or longer than the new media.
    public var skipped: [UUID] = []

    public init(replaced: [UUID] = [], skipped: [UUID] = []) { self.replaced = replaced; self.skipped = skipped }
}

extension Clip {
    /// Every keyframe kept in media time moved by `delta` (clip settings, effects, masks, audio effects, the look's
    /// intensity), so each stays at the same place in the clip when its start in the media moves by `delta`.
    mutating func shiftSourceKeyframes(by delta: Time) {
        guard delta != .zero else { return }
        mapSourceKeyframes { $0 + delta }
    }

    /// Every keyframe kept in media time moved to a new time (`map` keeps their order).
    mutating func mapSourceKeyframes(_ map: (Time) -> Time) {
        func moved(_ keys: [Keyframe]) -> [Keyframe] {
            var out: [Keyframe] = []
            for var k in keys {
                k.time = map(k.time)
                // Two keys landing on one time (a picture's keys of a sped-up clip): the later one stays.
                if let last = out.last, last.time >= k.time { out.removeLast() }
                out.append(k)
            }
            return out
        }
        for p in ClipProperty.allCases { keyframes[p] = moved(keyframes[p]) }
        for e in effects.indices {
            for key in Array(effects[e].parameters.keys) {
                if let a = effects[e].parameters[key] { effects[e].parameters[key]?.keyframes = moved(a.keyframes) }
            }
        }
        for m in masks.indices {
            for p in MaskParameter.allCases { masks[m][p].keyframes = moved(masks[m][p].keyframes) }
        }
        for e in audioEffects.indices {
            for key in Array(audioEffects[e].parameters.keys) {
                if let a = audioEffects[e].parameters[key] { audioEffects[e].parameters[key]?.keyframes = moved(a.keyframes) }
            }
        }
        if color.lut != nil { color.lut!.intensityKeyframes = moved(color.lut!.intensityKeyframes) }
        color.keyframes = color.keyframes.mapValues { moved($0) }
    }
}

extension Project {
    /// Whether a media item can take a clip's place, or be replaced: a file (video, picture, sound) or a nested
    /// sequence, not a title or an adjustment layer.
    static func isReplaceable(_ item: MediaItem) -> Bool {
        item.kind == .video || item.kind == .image || item.kind == .audio || item.kind == .sequence
    }

    /// Whether `replaceClipMedia` can put this media item in this clip's place (as far as the kinds go; the new media
    /// may still be too short).
    public func canReplace(_ clipID: UUID, with mediaID: UUID) -> Bool {
        guard let at = locate(clipID), let new = mediaItem(mediaID), Project.isReplaceable(new),
              let old = mediaItem(tracks[at.track].clips[at.clip].mediaID), Project.isReplaceable(old) else { return false }
        return Project.fits(new, on: tracks[at.track].kind) && (try? checkPlaceable(new)) != nil
    }

    /// The clip as it would be with another media item (`alignment` as `replaceClipMedia`), or why not.
    func replaced(_ clip: Clip, on kind: TrackKind, with item: MediaItem, alignment: ReplaceAlignment) throws -> Clip {
        guard let old = mediaItem(clip.mediaID), Project.isReplaceable(old), Project.isReplaceable(item) else {
            throw EditError.wrongTrackKind
        }
        guard Project.fits(item, on: kind) else { throw EditError.wrongTrackKind }
        try checkPlaceable(item)
        var out = clip
        out.mediaID = item.id
        out.multicamAngle = nil
        if old.id != item.id { out.stabilization = nil }
        // Sound effects only on media with sound.
        let sounds = item.kind == .audio || ((item.kind == .video || item.kind == .sequence) && item.hasAudio)
        if !sounds || clip.freeze { out.audioEffects = [] }
        // A sound track the new media doesn't have: its first.
        if let stream = clip.audioStream, stream > 0, stream >= item.audioStreamCount { out.audioStream = nil }
        if item.hasNoLength {
            // A picture: normal speed from its start; keyframes stay where they were in the clip.
            out.speed = 1; out.speedRamp = nil; out.reversed = false; out.freeze = false
            out.sourceStart = .zero
            let before = clip
            out.mapSourceKeyframes { before.timelineTime(atSource: $0) - before.start }
            return out
        }
        // Media with a length: the clip keeps its speed, ramp, reverse and freeze, so it plays as much as before.
        // (A picture had speed 1 and no ramp, so it plays as much as its length.)
        let need = clip.freeze ? Time.zero : clip.sourceDuration
        let slack = Time(flicks: 64)
        guard need <= item.duration + slack, item.duration > .zero else { throw EditError.noRoom }
        var start: Time
        switch alignment {
        case .sourceIn:
            start = sourceMarks(of: item.id)?.inPoint ?? .zero
        case .sameSourceTime:
            start = old.hasNoLength ? .zero : clip.sourceStart
        case .match(let sourceTime, let timelineTime):
            let t = timelineTime.clamped(clip.start, clip.end)
            // Media time is the clip's start in the media plus how far it has played by `t` (backwards too).
            start = sourceTime - (clip.sourceTime(at: t) - clip.sourceStart)
        }
        let latest = clip.freeze ? max(.zero, item.duration - frame) : max(.zero, item.duration - need)
        start = start.clamped(.zero, latest)
        // A nested sequence's time is on the project's frames: a compound clip starts in it on one (or unnesting it
        // would cut its content between frames).
        if item.kind == .sequence { start = max(.zero, settings.frameRate.floor(start)) }
        out.sourceStart = start
        out.shiftSourceKeyframes(by: start - clip.sourceStart)
        return out
    }

    /// Puts another media item in a clip's place (see the top of ReplaceClip.swift). With `linkedSound`, the clips
    /// linked to it that play the same media (its sound clip, or its picture) are replaced the same way; a sound
    /// clip goes when the new media has no sound, and a picture stays (unlinked, silent) when the new media is
    /// sound only. Without, only the clip changes and comes out of its link group (a picture whose sound clip stays
    /// is silenced). Gives the ids of the clips replaced. One edit.
    @discardableResult
    public mutating func replaceClipMedia(_ clipID: UUID, with mediaID: UUID, alignment: ReplaceAlignment = .sourceIn,
                                          linkedSound: Bool = true) throws -> [UUID] {
        guard let item = mediaItem(mediaID) else { throw EditError.noSuchMedia }
        let group = try unlockedGroup(clipID)
        let main = tracks[group[0].track].clips[group[0].clip]
        let next = try replaced(main, on: tracks[group[0].track].kind, with: item, alignment: alignment)
        return try transact { p in
            guard linkedSound, let link = main.linkID else {
                if let link = main.linkID { p.dissolveLink(link) }
                let at = try p.located(clipID)
                var clip = next
                clip.linkID = nil
                clip.muted = p.tracks[at.track].clips[at.clip].muted
                p.tracks[at.track].clips[at.clip] = clip
                return [clipID]
            }
            var done: [UUID] = []
            var gone = Set<UUID>()
            var unlinkAll = false
            for at in group {
                let member = p.tracks[at.track].clips[at.clip]
                guard member.mediaID == main.mediaID else { continue }
                let kind = p.tracks[at.track].kind
                if kind == .audio, member.id != main.id, !member.playsAllAudioStreams,
                   member.audioStreamIndex > 0, member.audioStreamIndex >= item.audioStreamCount {
                    // The sound clip of a stream the new media doesn't have goes.
                    gone.insert(member.id)
                } else if Project.fits(item, on: kind) {
                    // Members play the same part of the same media, so they get the same start and stay in sync.
                    p.tracks[at.track].clips[at.clip] = try p.replaced(member, on: kind, with: item, alignment: alignment)
                    done.append(member.id)
                } else if kind == .audio {
                    // The new picture has no sound: its old sound goes.
                    gone.insert(member.id)
                } else {
                    // Sound replaced under a picture: the picture stays as it was, silent and on its own.
                    p.tracks[at.track].clips[at.clip].muted = true
                    unlinkAll = true
                }
            }
            if !gone.isEmpty {
                for t in p.tracks.indices { p.tracks[t].clips.removeAll { gone.contains($0.id) } }
            }
            if unlinkAll {
                for g in p.linkLocations(link) { p.tracks[g.track].clips[g.clip].linkID = nil }
            }
            p.repairLinks()
            return done
        }
    }

    /// Puts another media item in place of every use of one (relink-like), in the timeline being edited and every
    /// nested sequence: each clip at the same media time (`sameSourceTime`), its linked sound with it. Clips on
    /// locked tracks, or longer than the new media, stay as they were (`skipped`). One edit.
    @discardableResult
    public mutating func replaceMediaEverywhere(_ oldID: UUID, with newID: UUID) throws -> ReplaceReport {
        guard let old = mediaItem(oldID), let new = mediaItem(newID) else { throw EditError.noSuchMedia }
        guard Project.isReplaceable(old), Project.isReplaceable(new) else { throw EditError.wrongTrackKind }
        guard oldID != newID else { return ReplaceReport() }
        // A sequence can't go inside itself: checked per timeline below.
        return transact { p in
            var report = ReplaceReport()
            func run(_ view: inout Project) {
                var pending = view.tracks.flatMap(\.clips).filter { $0.mediaID == oldID }.map(\.id)
                while let id = pending.first {
                    pending.removeFirst()
                    guard let clip = view.clip(id), clip.mediaID == oldID else { continue }
                    do {
                        let ids = try view.transact { try $0.replaceClipMedia(id, with: newID, alignment: .sameSourceTime) }
                        report.replaced += ids
                        pending.removeAll { ids.contains($0) }
                    } catch {
                        report.skipped.append(id)
                    }
                }
            }
            run(&p)
            for i in p.nested.indices where p.nested[i].id != p.focusedSequence {
                var view = p
                view.tracks = p.nested[i].tracks
                view.focusedSequence = p.nested[i].id
                run(&view)
                p.nested[i].tracks = view.tracks
            }
            p.refreshNestedMedia()
            return report
        }
    }
}
