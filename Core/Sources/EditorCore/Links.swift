import Foundation

/// A link can contain separate recordings. Only a matching medium supplies
/// the picture's own sound, even if that sound clip is muted or disabled.
struct SoundPartner: Hashable {
    let link: UUID
    let media: UUID

    init?(_ clip: Clip) {
        guard let link = clip.linkID else { return nil }
        self.link = link
        media = clip.mediaID
    }
}

// Linked clips (as in Premiere): a video placed on a video track gets its sound as a clip of its own on an audio
// track, and the two are linked (the same `Clip.linkID`). Moving, trimming, cutting, removing, copying or changing
// the speed of one does the same to the other, so a link group always shares one place and length: its clips
// start and end together, and clips of the same media also play the same part of it (same source start and speed).
// The video clip's own sound is then not played: its sound clip plays it (`playsOwnSound`), with that clip's
// volume and audio effects.
//
// Rules worth knowing:
// - An edit refuses (trackLocked) if any clip of the group is on a locked track.
// - A ripple moves the tracks of linked clips along too (like Premiere's sync lock); if one of those tracks is
//   locked, or a clip there is in the way when closing a gap, the edit refuses and nothing changes.
// - An overwrite that cuts into a group on only some of its tracks unlinks that group first (the rest of it stays
//   as it was).
// - Unlinking a picture from its sound clip silences the video clip (`muted`), so the sound isn't heard twice.
// - Old projects have no links: their video clips play their own sound as before.
extension Project {
    /// Where each clip of a link group is.
    func linkLocations(_ link: UUID) -> [(track: Int, clip: Int)] {
        var out: [(track: Int, clip: Int)] = []
        for (t, track) in tracks.enumerated() {
            for (c, clip) in track.clips.enumerated() where clip.linkID == link { out.append((t, c)) }
        }
        return out
    }

    /// A clip and the clips linked to it, the clip itself first. Throws if any of them is on a locked track.
    func unlockedGroup(_ clipID: UUID) throws -> [(track: Int, clip: Int)] {
        let at = try located(clipID)
        var group = [at]
        if let link = tracks[at.track].clips[at.clip].linkID {
            group += linkLocations(link).filter { $0 != at }
        }
        guard !group.contains(where: { tracks[$0.track].locked }) else { throw EditError.trackLocked }
        return group
    }

    /// The clip and every clip linked to it (just the clip when it isn't linked; none when there is no such clip),
    /// for selecting them together.
    public func linkedClips(of clipID: UUID) -> [Clip] {
        guard let clip = clip(clipID) else { return [] }
        guard let link = clip.linkID else { return [clip] }
        return [clip] + linkLocations(link).map { tracks[$0.track].clips[$0.clip] }.filter { $0.id != clipID }
    }

    /// For a clip on a video track: the linked clip on an audio track that plays its sound, if any.
    public func linkedSound(of clip: Clip) -> Clip? {
        guard let key = SoundPartner(clip), let at = locate(clip.id), tracks[at.track].kind == .video else { return nil }
        for track in tracks where track.kind == .audio {
            if let sound = track.clips.first(where: { SoundPartner($0) == key }) { return sound }
        }
        return nil
    }

    /// Whether a clip's own sound is played: it has sound, and it isn't a picture whose sound is played by a linked
    /// sound clip. (Being muted, or on a muted track, is apart from this.)
    public func playsOwnSound(_ clip: Clip) -> Bool {
        hasSound(clip) && linkedSound(of: clip) == nil
    }

    /// Ends a link group. A picture whose sound clip was in it is silenced, so that sound isn't heard twice.
    mutating func dissolveLink(_ link: UUID) {
        let members = linkLocations(link)
        let sounds = Set(members.filter { tracks[$0.track].kind == .audio }.map { tracks[$0.track].clips[$0.clip].mediaID })
        for at in members {
            if tracks[at.track].kind == .video, sounds.contains(tracks[at.track].clips[at.clip].mediaID) {
                tracks[at.track].clips[at.clip].muted = true
            }
            tracks[at.track].clips[at.clip].linkID = nil
        }
    }

    // MARK: Link and unlink

    /// Unlinks a clip from the clips linked to it (the whole group comes apart). A video clip whose sound clip was
    /// linked to it is silenced: the sound clip goes on playing its sound. Nothing happens to a clip that isn't linked.
    public mutating func unlink(_ clipID: UUID) throws {
        let group = try unlockedGroup(clipID)
        guard let link = tracks[group[0].track].clips[group[0].clip].linkID else { return }
        dissolveLink(link)
    }

    /// Links clips so they are edited together. They must be at the same place and of the same length, each on a
    /// track of its own, and clips of the same media must play the same part of it (lip sync); else `notLinkable`.
    /// A clip already linked brings its group along. Gives the new link id.
    @discardableResult
    public mutating func link(_ clipIDs: [UUID]) throws -> UUID {
        var ids: [UUID] = []
        for id in clipIDs {
            for clip in try unlockedGroup(id).map({ tracks[$0.track].clips[$0.clip] }) where !ids.contains(clip.id) {
                ids.append(clip.id)
            }
        }
        guard ids.count > 1 else { throw EditError.notLinkable }
        let at = ids.compactMap { locate($0) }
        let clips = at.map { tracks[$0.track].clips[$0.clip] }
        guard Set(at.map(\.track)).count == at.count,
              clips.allSatisfy({ $0.start == clips[0].start && $0.duration == clips[0].duration }) else {
            throw EditError.notLinkable
        }
        for a in clips {
            for b in clips where a.mediaID == b.mediaID && !a.playsSameTime(as: b) {
                throw EditError.notLinkable
            }
        }
        let link = UUID()
        for a in at { tracks[a.track].clips[a.clip].linkID = link }
        return link
    }

    /// Takes away links that no longer hold (a group of one, clips that no longer match): used after edits that
    /// change clips one by one, such as relinking a file.
    mutating func repairLinks() {
        var groups: [UUID: [Clip]] = [:]
        for track in tracks { for clip in track.clips { if let l = clip.linkID { groups[l, default: []].append(clip) } } }
        for (link, clips) in groups where clips.count < 2 || !linkProblems(clips).isEmpty { dissolveLink(link) }
    }

    // MARK: Checking

    func linkProblems() -> [String] {
        var groups: [UUID: [Clip]] = [:]
        var tracksOf: [UUID: [Int]] = [:]
        for (t, track) in tracks.enumerated() {
            for clip in track.clips {
                guard let l = clip.linkID else { continue }
                groups[l, default: []].append(clip)
                tracksOf[l, default: []].append(t)
            }
        }
        var out: [String] = []
        for (link, clips) in groups {
            if clips.count < 2 { out.append("a link group of one clip") }
            if let ts = tracksOf[link], Set(ts).count != ts.count { out.append("two linked clips on one track") }
            out += linkProblems(clips)
        }
        return out
    }

    func linkProblems(_ clips: [Clip]) -> [String] {
        guard let first = clips.first else { return [] }
        var out: [String] = []
        if clips.contains(where: { $0.start != first.start || $0.duration != first.duration }) {
            out.append("linked clips out of step")
        }
        for a in clips {
            if clips.contains(where: { $0.mediaID == a.mediaID && !$0.playsSameTime(as: a) }) {
                out.append("linked picture and sound out of sync")
                break
            }
        }
        return out
    }
}
