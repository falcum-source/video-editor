import Foundation

// Copying and pasting clips, as in Premiere: ⌘C / ⌘X copy or cut the selected clips, ⌘V pastes them at the playhead
// over what is there, ⇧⌘V pastes them in (later clips move along), ⌥-drag (`duplicate(clips:to:)`) puts copies
// somewhere else at once.
//
// - What is copied: the clips asked for with everything that goes with them (their linked clips and their groups),
//   with their settings, effects, keyframes, masks, speed and titles; a transition into a clip only when the clip
//   it comes from is copied too and touches it. They keep their places relative to each other, in time and in
//   tracks (V1 and V3 copied go on two tracks with one between them).
// - A `ClipClipboard` is a plain value that can be saved (JSON, `encoded()`), so it goes on the system clipboard
//   and pastes into another project: it carries the media items its clips use (and the nested sequences a compound
//   clip shows, with theirs). Paste adds the ones the project lacks; the engine copies their files.
// - Paste gives every clip a new id (and new effect and mask ids); linked clips stay linked to each other and a
//   copied group becomes a new group of its own. Tracks that aren't there yet are added.
// - Into a project with another frame rate, places and lengths are put on its frames (never longer than they were).
public struct ClipClipboard: Hashable, Codable, Sendable {
    /// Raised when the saved form changes in a way an older app can't read.
    public static let currentFormat = 1
    /// The type the engine puts it on the system clipboard under (and the app declares).
    public static let typeIdentifier = "com.destinova.studio.clips"

    public enum Failure: Error, Equatable {
        /// Made by a newer app.
        case newerFormat(Int)
    }

    /// The clips of one copied track.
    public struct Lane: Hashable, Codable, Sendable {
        public var kind: TrackKind
        /// Its place among the copied tracks of its kind, from the first one: up for video (0 is the lowest video
        /// track copied), down for sound (0 is the top sound track copied). Tracks in between that had nothing
        /// copied keep their place.
        public var offset: Int
        /// The track's name where it was copied (for showing).
        public var trackName: String
        /// In time order; `start` counts from the earliest copied clip's start.
        public var clips: [Clip]

        public init(kind: TrackKind, offset: Int, trackName: String, clips: [Clip]) {
            self.kind = kind; self.offset = offset; self.trackName = trackName; self.clips = clips
        }
    }

    public var format: Int
    /// The project it was copied from, and the nested sequence if one was being edited.
    public var sourceProject: UUID
    public var sourceSequence: UUID?
    /// The frame rate it was copied at.
    public var frameRate: FrameRate
    /// The place, among the tracks of its kind, of the lowest video track and the top sound track copied (where a
    /// paste puts them when it isn't told).
    public var videoBase: Int
    public var audioBase: Int
    public var lanes: [Lane]
    /// Every media item a clip uses, and the media of the nested sequences below.
    public var media: [MediaItem]
    /// The nested sequences the compound clips show (and the ones those show).
    public var nested: [NestedSequence]
    /// The clip asked for first: where Paste Attributes takes its settings from.
    public var primary: UUID?

    public init(sourceProject: UUID, sourceSequence: UUID? = nil, frameRate: FrameRate, videoBase: Int = 0,
                audioBase: Int = 0, lanes: [Lane], media: [MediaItem] = [], nested: [NestedSequence] = [],
                primary: UUID? = nil) {
        format = ClipClipboard.currentFormat
        self.sourceProject = sourceProject; self.sourceSequence = sourceSequence; self.frameRate = frameRate
        self.videoBase = videoBase; self.audioBase = audioBase; self.lanes = lanes; self.media = media
        self.nested = nested; self.primary = primary
    }

    public var isEmpty: Bool { lanes.allSatisfy(\.clips.isEmpty) }
    public var clipCount: Int { lanes.reduce(0) { $0 + $1.clips.count } }
    /// From the earliest copied clip's start to the latest one's end.
    public var duration: Time { lanes.flatMap(\.clips).map(\.end).max() ?? .zero }
    public var clips: [Clip] { lanes.flatMap(\.clips) }
    public var hasVideo: Bool { lanes.contains { $0.kind == .video && !$0.clips.isEmpty } }
    public var hasAudio: Bool { lanes.contains { $0.kind == .audio && !$0.clips.isEmpty } }

    /// The media items whose files a paste into another project needs (videos, sound and pictures; titles,
    /// adjustment layers and nested sequences have none).
    public var mediaWithFiles: [MediaItem] { media.filter { $0.kind == .video || $0.kind == .audio || $0.kind == .image } }

    /// The clip Paste Attributes takes its settings from (the clip asked for first, else the first copied), and the
    /// clip that plays its sound (its linked sound clip, when that was copied too).
    public var attributeSource: (picture: Clip, sound: Clip)? {
        let all = clips
        guard let first = all.first(where: { $0.id == primary }) ?? all.first else { return nil }
        let audioIDs = Set(lanes.filter { $0.kind == .audio }.flatMap(\.clips).map(\.id))
        if !audioIDs.contains(first.id), let link = first.linkID,
           let sound = all.first(where: { $0.linkID == link && $0.mediaID == first.mediaID && audioIDs.contains($0.id) }) {
            return (first, sound)
        }
        return (first, first)
    }

    /// Whether the clip given is on a sound lane.
    func isSound(_ clipID: UUID) -> Bool {
        lanes.contains { $0.kind == .audio && $0.clips.contains { $0.id == clipID } }
    }

    /// For the system clipboard.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> ClipClipboard {
        struct Head: Decodable { var format: Int }
        let format = try JSONDecoder().decode(Head.self, from: data).format
        guard format <= ClipClipboard.currentFormat else { throw Failure.newerFormat(format) }
        return try JSONDecoder().decode(ClipClipboard.self, from: data)
    }
}

extension Project {
    // MARK: Copy

    /// The clips (with their links and groups) as a clipboard. `noSuchClip` when none of them is there. Changes
    /// nothing: a cut is a copy and then `remove(clips:)`.
    public func copy(clips clipIDs: [UUID]) throws -> ClipClipboard {
        let ids = selectionClosure(clipIDs)
        guard !ids.isEmpty else { throw EditError.noSuchClip }
        let chosen = Set(ids)
        let picked = tracks.indices.filter { t in tracks[t].clips.contains { chosen.contains($0.id) } }
        let earliest = tracks.flatMap(\.clips).filter { chosen.contains($0.id) }.map(\.start).min()!
        let video = tracks.indices.filter { tracks[$0].kind == .video }
        let audio = tracks.indices.filter { tracks[$0].kind == .audio }
        let videoBase = picked.compactMap { video.firstIndex(of: $0) }.min() ?? 0
        let audioBase = picked.compactMap { audio.firstIndex(of: $0) }.min() ?? 0

        var lanes: [ClipClipboard.Lane] = []
        for t in picked {
            let track = tracks[t]
            var clips: [Clip] = []
            for (i, clip) in track.clips.enumerated() where chosen.contains(clip.id) {
                var c = clip
                c.start -= earliest
                // A transition only from a clip that comes along and touches this one.
                let before = i > 0 ? track.clips[i - 1] : nil
                if !(before.map { chosen.contains($0.id) && $0.end == clip.start } ?? false) { c.transitionIn = nil }
                clips.append(c)
            }
            let offset = track.kind == .video ? (video.firstIndex(of: t) ?? 0) - videoBase
                                              : (audio.firstIndex(of: t) ?? 0) - audioBase
            lanes.append(ClipClipboard.Lane(kind: track.kind, offset: offset, trackName: track.name, clips: clips))
        }

        // The media they use, and the nested sequences (with their media) compound clips show, all the way down.
        var mediaIDs: [UUID] = [], seenMedia = Set<UUID>(), sequences: [NestedSequence] = []
        var queue = lanes.flatMap(\.clips).map(\.mediaID)
        while !queue.isEmpty {
            let id = queue.removeFirst()
            guard seenMedia.insert(id).inserted, let item = mediaItem(id) else { continue }
            mediaIDs.append(id)
            if item.kind == .sequence, let ts = sequenceTracks(id), var seq = nestedSequence(id) {
                seq.tracks = ts   // the sequence being edited: as it is now
                sequences.append(seq)
                queue += ts.flatMap(\.clips).map(\.mediaID)
            }
        }
        let primary = clipIDs.first { chosen.contains($0) }
        return ClipClipboard(sourceProject: id, sourceSequence: focusedSequence, frameRate: settings.frameRate,
                             videoBase: videoBase, audioBase: audioBase, lanes: lanes,
                             media: mediaIDs.compactMap { mediaItem($0) }, nested: sequences, primary: primary)
    }

    // MARK: Paste

    /// Puts a clipboard's clips on the timeline with their earliest start at `time` (snapped to a frame), each
    /// copied track on a track of its kind: the lowest copied video track on `videoTrack`, the top copied sound
    /// track on `audioTrack`, the others above or below them as they were (nil: the same track numbers they were
    /// copied from). Tracks that aren't there are added. `mode`: `.overwrite` (Premiere's Paste, ⌘V) replaces what
    /// the clips cover; `.ripple` (Paste Insert, ⇧⌘V) moves what comes later on those tracks along by the copied
    /// stretch; `.nearestFree` puts them at the nearest time where they all fit. Media and nested sequences the
    /// project lacks are added. Gives the new clips' ids, in timeline order.
    ///
    /// Refused: `nothingToPaste` for an empty clipboard, `wrongTrackKind` for a track of the wrong kind,
    /// `trackLocked`, `NestError.wouldContainItself` for a compound clip of the sequence being edited.
    @discardableResult
    public mutating func paste(_ board: ClipClipboard, at time: Time, videoTrack: UUID? = nil, audioTrack: UUID? = nil,
                               mode: PlaceMode = .overwrite) throws -> [UUID] {
        func base(_ id: UUID?, _ kind: TrackKind, _ fallback: Int) throws -> Int {
            guard let id else { return fallback }
            let t = try trackIndex(id)
            guard tracks[t].kind == kind else { throw EditError.wrongTrackKind }
            return tracks.indices.filter { tracks[$0].kind == kind }.firstIndex(of: t) ?? 0
        }
        let v = try base(videoTrack, .video, board.videoBase), a = try base(audioTrack, .audio, board.audioBase)
        return try transact { p in try p.pasteNow(board, at: time, videoBase: v, audioBase: a, mode: mode) }
    }

    private mutating func pasteNow(_ board: ClipClipboard, at time: Time, videoBase: Int, audioBase: Int,
                                   mode: PlaceMode) throws -> [UUID] {
        guard !board.isEmpty else { throw EditError.nothingToPaste }
        // What the project lacks.
        var addedSequence = false
        for item in board.media where mediaItem(item.id) == nil {
            media.append(item)
            if item.kind == .sequence { addedSequence = true }
        }
        for var seq in board.nested where nestedSequence(seq.id) == nil && seq.id != focusedSequence {
            if board.frameRate != settings.frameRate {
                // Its clips on this project's frames, as a change of frame rate does.
                var view = self
                view.tracks = seq.tracks
                view.snapToFrames()
                view.repairLinks()
                seq.tracks = view.tracks
            }
            // Its clips may still be in this project under the same ids (the nest that made it was undone, or it
            // was unnested): new ones, so no clip is in two timelines.
            seq.renewClipIDs()
            nested.append(seq)
            addedSequence = true
        }
        if addedSequence { refreshNestedMedia() }
        for clip in board.clips {
            guard let item = mediaItem(clip.mediaID) else { throw EditError.noSuchMedia }
            try checkPlaceable(item)
        }

        // The tracks: as many as needed, then where each copied track goes.
        let lanes = board.lanes.filter { !$0.clips.isEmpty }
        for kind in [TrackKind.video, .audio] {
            let base = kind == .video ? videoBase : audioBase
            let needed = (lanes.filter { $0.kind == kind }.map(\.offset).max()).map { base + $0 + 1 } ?? 0
            while tracks.filter({ $0.kind == kind }).count < needed { addTrack(kind) }
        }
        let video = tracks.indices.filter { tracks[$0].kind == .video }
        let audio = tracks.indices.filter { tracks[$0].kind == .audio }
        func target(_ lane: ClipClipboard.Lane) throws -> Int {
            let list = lane.kind == .video ? video : audio
            let i = (lane.kind == .video ? videoBase : audioBase) + lane.offset
            guard list.indices.contains(i) else { throw EditError.noSuchTrack }
            return list[i]
        }

        // New clips: new ids, links among themselves, a group of their own; on this project's frames.
        let rate = settings.frameRate
        let start = max(.zero, rate.snap(time))
        let sameRate = board.frameRate == rate
        var links: [UUID: UUID] = [:], groups: [UUID: UUID] = [:]
        var items: [(clip: Clip, track: Int)] = []
        for lane in lanes {
            let t = try target(lane)
            guard !tracks[t].locked else { throw EditError.trackLocked }
            var previousEnd: Time?
            for old in lane.clips {
                guard let item = mediaItem(old.mediaID), Project.fits(item, on: lane.kind) else { throw EditError.wrongTrackKind }
                var clip = old
                clip.id = UUID()
                clip.renewEffectIDs()
                clip.linkID = old.linkID.map { l in links[l] ?? { let n = UUID(); links[l] = n; return n }() }
                clip.groupID = old.groupID.map { g in groups[g] ?? { let n = UUID(); groups[g] = n; return n }() }
                if sameRate {
                    clip.start = start + old.start
                } else {
                    // Both ends on this project's frames, never longer than it was (so it stays inside its media).
                    let s = rate.snap(start + old.start), e = rate.snap(start + old.end)
                    let length = max(frame, min(e - s, rate.floor(old.duration)))
                    clip.rewindow(from: .zero, to: length)
                    clip.duration = length
                    clip.start = s
                    // Made a frame long here from less at the end of its media: it starts that much earlier in it.
                    if let source = sourceLength(of: clip), clip.sourceStart + clip.sourceDuration > source {
                        clip.sourceStart = max(.zero, source - clip.sourceDuration)
                    }
                    clampFades(&clip)
                    if let end = previousEnd, clip.start < end { continue }   // shorter than a frame here
                }
                previousEnd = clip.end
                items.append((clip, t))
            }
        }
        guard !items.isEmpty else { throw EditError.nothingToPaste }

        let shift = try makeRoom(for: items.map { ($0.clip.range, $0.track) }, by: .zero, mode: mode)
        for i in items.indices { items[i].clip.start += shift }
        put(items)
        if !sameRate { repairLinks() }
        pruneGroups()
        // A compound clip copied before its sequence got shorter inside plays past its end: its media lengthens.
        if items.contains(where: { mediaItem($0.clip.mediaID)?.kind == .sequence }) { refreshNestedMedia() }
        let placed = Set(items.map(\.clip.id))
        return tracks.flatMap(\.clips).map(\.id).filter { placed.contains($0) }
    }

    // MARK: Duplicate

    /// Copies of clips (with their links and groups) somewhere else at once, as an Option-drag in Premiere: their
    /// earliest start at `start`, `videoTracks` tracks up and `audioTracks` tracks down from where they are (as
    /// `move(clips:…)`), placed as `paste` does (`.overwrite` by default). Gives the copies' ids.
    @discardableResult
    public mutating func duplicate(clips clipIDs: [UUID], to start: Time, videoTracks: Int = 0, audioTracks: Int = 0,
                                   mode: PlaceMode = .overwrite) throws -> [UUID] {
        for id in clipIDs { _ = try located(id) }
        let board = try copy(clips: clipIDs)
        let v = board.videoBase + videoTracks, a = board.audioBase + audioTracks
        guard v >= 0, a >= 0 else { throw EditError.noSuchTrack }
        // Only up to the tracks there are: a duplicate makes no new tracks.
        for lane in board.lanes {
            let count = tracks.filter { $0.kind == lane.kind }.count
            guard (lane.kind == .video ? v : a) + lane.offset < count else { throw EditError.noSuchTrack }
        }
        return try transact { p in try p.pasteNow(board, at: start, videoBase: v, audioBase: a, mode: mode) }
    }

    /// Where the latest of these clips (with their links and groups) ends: where Duplicate puts the copies.
    public func end(ofClips clipIDs: [UUID]) -> Time? {
        selectionClosure(clipIDs).compactMap { clip($0)?.end }.max()
    }
}

extension NestedSequence {
    /// New ids for its clips, their effects, and the links and groups among them.
    mutating func renewClipIDs() {
        var links: [UUID: UUID] = [:], groups: [UUID: UUID] = [:]
        for t in tracks.indices {
            for c in tracks[t].clips.indices {
                var clip = tracks[t].clips[c]
                clip.id = UUID()
                clip.renewEffectIDs()
                clip.linkID = clip.linkID.map { l in links[l] ?? { let n = UUID(); links[l] = n; return n }() }
                clip.groupID = clip.groupID.map { g in groups[g] ?? { let n = UUID(); groups[g] = n; return n }() }
                tracks[t].clips[c] = clip
            }
        }
    }
}
