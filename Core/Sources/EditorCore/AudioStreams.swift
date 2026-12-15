import Foundation

// Files with several sound tracks ("audio streams"), as game recordings often have: OBS can put the game, the
// microphone and voice chat on tracks of their own, and an iPhone or iPad screen recording with the microphone on
// keeps the microphone apart from the app's sound.
//
// - Import notes every sound track of a file on its media item (`MediaItem.audioStreams`, in the file's order).
//   Items brought in before this have none noted and count as one stream (the first track, as they always played).
// - A clip plays one stream (`Clip.audioStream`, nil = the first) or all of them mixed (`Clip.allAudioStreams`).
// - Placing a video with N streams (as in Premiere) gives N linked sound clips on N audio tracks, one per stream,
//   adding tracks where needed (`AudioStreamLayout.separate`); or one sound clip that plays them all mixed
//   (`.merged`). The project's choice is `ProjectSettings.audioStreamLayout`; each placing can ask for the other.
// - The clips of one stream each are ordinary linked clips: they move, trim, split, ripple, copy and nest together,
//   and each keeps its stream. `setAudioStream`, `mergeAudioStreams` and `separateAudioStreams` change it later.

/// One sound track of a media file.
public struct MediaAudioStream: Hashable, Codable, Sendable {
    /// Its place among the file's sound tracks (0 = the first): what `Clip.audioStream` refers to.
    public var index: Int
    /// The file's own id for the track (0 when unknown), to find it again in the file.
    public var trackID: Int
    /// 1 mono, 2 stereo, … (0 when unknown).
    public var channels: Int
    /// The track's name, where the file gives one ("Mic", "Game", "Discord").
    public var name: String?
    /// Its language tag, where the file gives one ("en", "nl-BE").
    public var language: String?
    /// How long it plays.
    public var duration: Time
    /// False for a track the file marks as switched off (an alternative players skip). It is still playable here.
    public var enabled: Bool

    public init(index: Int, trackID: Int = 0, channels: Int = 0, name: String? = nil, language: String? = nil,
                duration: Time = .zero, enabled: Bool = true) {
        self.index = index; self.trackID = trackID; self.channels = channels; self.name = name
        self.language = language; self.duration = duration; self.enabled = enabled
    }

    private enum CodingKeys: String, CodingKey { case index, trackID, channels, name, language, duration, enabled }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        index = try c.decode(Int.self, forKey: .index)
        trackID = try c.decodeIfPresent(Int.self, forKey: .trackID) ?? 0
        channels = try c.decodeIfPresent(Int.self, forKey: .channels) ?? 0
        name = try c.decodeIfPresent(String.self, forKey: .name)
        language = try c.decodeIfPresent(String.self, forKey: .language)
        duration = try c.decodeIfPresent(Time.self, forKey: .duration) ?? .zero
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    /// Words in a track's name that mean someone talking on it.
    static let voiceWords = ["mic", "voice", "vocal", "chat", "discord", "commentary", "narrat", "speech", "dialog",
                             "talk", "party", "comms", "teamspeak", "headset", "microphone"]

    /// Whether its name says it is someone talking (a microphone, voice chat, commentary).
    public var namedLikeVoice: Bool {
        guard let name = name?.lowercased(), !name.isEmpty else { return false }
        return MediaAudioStream.voiceWords.contains { name.contains($0) }
    }

    /// For a stream list: "Track 2 · Mic · mono".
    public var label: String {
        var parts = ["Track \(index + 1)"]
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty { parts.append(name) }
        switch channels {
        case 1: parts.append("mono")
        case 2: parts.append("stereo")
        case let n where n > 2: parts.append("\(n) channels")
        default: break
        }
        return parts.joined(separator: " · ")
    }
}

/// How a file with several sound tracks is placed.
public enum AudioStreamLayout: String, Codable, CaseIterable, Sendable {
    /// One linked sound clip per stream, each on an audio track of its own (as Premiere does).
    case separate
    /// One sound clip that plays every stream mixed together.
    case merged

    public var title: String {
        switch self {
        case .separate: return "Each audio track on its own"
        case .merged: return "All audio tracks in one clip"
        }
    }
}

extension MediaItem {
    /// How many sound streams it has: those noted at import, else one if it has sound (items from before streams
    /// were noted, nested sequences).
    public var audioStreamCount: Int {
        guard kind == .video || kind == .audio || kind == .sequence else { return 0 }
        if let streams = audioStreams, !streams.isEmpty { return streams.count }
        return hasAudio || kind == .audio ? 1 : 0
    }

    /// A stream by its index, if noted.
    public func audioStream(_ index: Int) -> MediaAudioStream? { audioStreams?.first { $0.index == index } }

    /// The streams that are most likely someone talking, for captions and transcripts: those named like a
    /// microphone or voice chat; else, in a file that mixes stereo with mono tracks, the mono ones (a microphone
    /// is usually mono, game and app sound stereo). Empty when nothing stands out (listen to all of them).
    public var likelyVoiceStreams: [Int] {
        guard let streams = audioStreams, streams.count > 1 else { return [] }
        let named = streams.filter(\.namedLikeVoice).map(\.index)
        if !named.isEmpty { return named }
        let mono = streams.filter { $0.channels == 1 }.map(\.index)
        if !mono.isEmpty, mono.count < streams.count, streams.contains(where: { $0.channels >= 2 }) { return mono }
        return []
    }
}

extension Clip {
    /// `audioStream` for a clip that plays every stream of its media mixed together.
    public static let allAudioStreams = -1

    /// Whether it plays every stream of its media mixed.
    public var playsAllAudioStreams: Bool { audioStream == Clip.allAudioStreams }

    /// The one stream it plays (0 when it plays them all: the first is the one shown for it).
    public var audioStreamIndex: Int { max(0, audioStream ?? 0) }

    /// The streams it plays of a media item that has `count` of them (none when it has none, or the clip asks for
    /// one the media doesn't have).
    public func audioStreams(of count: Int) -> [Int] {
        guard count > 0 else { return [] }
        if playsAllAudioStreams { return Array(0..<count) }
        return audioStreamIndex < count ? [audioStreamIndex] : []
    }
}

extension Project {
    /// The streams a clip's sound plays (none for a clip without sound).
    public func audioStreams(of clip: Clip) -> [Int] {
        guard let item = mediaItem(clip.mediaID) else { return [] }
        return clip.audioStreams(of: item.audioStreamCount)
    }

    /// Audio tracks for the sound clips of `count` streams placed together: `first` (or the first track that isn't
    /// locked and, given a range, is free there) for the first stream, then the next ones below it that are
    /// likewise, adding tracks at the bottom when there are no more. Each index is different.
    mutating func audioTracks(forStreams count: Int, first: Int?, freeOver range: TimeRange?) -> [Int] {
        func usable(_ t: Int) -> Bool {
            tracks[t].kind == .audio && !tracks[t].locked
                && !(range.map { r in tracks[t].clips.contains { $0.range.overlaps(r) } } ?? false)
        }
        var out: [Int] = []
        var cursor = 0
        if let first {
            out.append(first)
            cursor = first + 1
        }
        while out.count < max(1, count) {
            if let t = (cursor..<tracks.count).first(where: { usable($0) && !out.contains($0) }) {
                out.append(t)
                cursor = t + 1
            } else {
                let id = addTrack(.audio)   // after every other track: no index before it changes
                let t = tracks.firstIndex { $0.id == id } ?? tracks.count - 1
                out.append(t)
                cursor = t + 1
            }
        }
        return out
    }

    /// The sound clips for placing a media item's sound from `sound` (a clip of it, already timed): one per stream
    /// on tracks from `audioTracks(forStreams:)` with `.separate`, or one playing every stream with `.merged`.
    /// A file with one stream gives `sound` as it is, on `first`.
    mutating func streamSoundClips(_ sound: Clip, item: MediaItem, layout: AudioStreamLayout, first: Int?,
                                   freeOver range: TimeRange?) -> [(clip: Clip, track: Int)] {
        let count = item.audioStreamCount
        guard count > 1 else { return [(sound, audioTracks(forStreams: 1, first: first, freeOver: range)[0])] }
        if layout == .merged {
            var one = sound
            one.audioStream = Clip.allAudioStreams
            return [(one, audioTracks(forStreams: 1, first: first, freeOver: range)[0])]
        }
        let ts = audioTracks(forStreams: count, first: first, freeOver: range)
        return ts.enumerated().map { i, t in
            var clip = sound
            if i > 0 {
                clip.id = UUID()
                clip.renewEffectIDs()
            }
            clip.audioStream = i == 0 ? nil : i
            return (clip, t)
        }
    }

    /// Plays another stream of the clip's media in a clip with sound (`Clip.allAudioStreams` for all of them, nil
    /// for the first). One edit; nothing else about the clip changes. Throws `noSound` for a clip without sound,
    /// `outOfRange` for a stream the media doesn't have.
    public mutating func setAudioStream(_ clipID: UUID, to stream: Int?) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        let clip = tracks[at.track].clips[at.clip]
        guard hasSound(clip), let item = mediaItem(clip.mediaID) else { throw EditError.noSound }
        if let stream, stream != Clip.allAudioStreams, !(0..<item.audioStreamCount).contains(stream) {
            throw EditError.outOfRange
        }
        tracks[at.track].clips[at.clip].audioStream = stream == 0 ? nil : stream
    }

    /// The sound clips of a clip's link group that play its media (on audio tracks), the clip's own first when it
    /// is one; just the clip when it isn't linked and has sound.
    func streamSiblings(of clipID: UUID) throws -> [(track: Int, clip: Int)] {
        let group = try unlockedGroup(clipID)
        let clip = tracks[group[0].track].clips[group[0].clip]
        let sounds = group.filter { tracks[$0.track].kind == .audio && tracks[$0.track].clips[$0.clip].mediaID == clip.mediaID }
        return sounds.isEmpty ? (hasSound(clip) ? [group[0]] : []) : sounds
    }

    /// Puts the sound of a clip's media into one clip that plays every stream (from a picture or any of its sound
    /// clips): the sound clip on the highest audio track stays and plays them all, the others go. One edit. Gives
    /// the sound clip that stays. Throws `noSound` when there is no sound clip.
    @discardableResult
    public mutating func mergeAudioStreams(_ clipID: UUID) throws -> Clip {
        let sounds = try streamSiblings(of: clipID).sorted { $0.track < $1.track }
        guard let keep = sounds.first else { throw EditError.noSound }
        let keepID = tracks[keep.track].clips[keep.clip].id
        let gone = Set(sounds.dropFirst().map { tracks[$0.track].clips[$0.clip].id })
        return try transact { p in
            for t in p.tracks.indices { p.tracks[t].clips.removeAll { gone.contains($0.id) } }
            let at = try p.located(keepID)
            if let item = p.mediaItem(p.tracks[at.track].clips[at.clip].mediaID), item.audioStreamCount > 1 {
                p.tracks[at.track].clips[at.clip].audioStream = Clip.allAudioStreams
            }
            p.repairLinks()
            return p.tracks[at.track].clips[at.clip]
        }
    }

    /// The other way: every stream of the clip's media as a sound clip of its own, linked with the clip (and its
    /// group), each on an audio track free there below the clip's sound (new tracks where needed). The sound clip
    /// there now keeps the first stream it played; volume, fades and sound effects are copied to the new ones.
    /// Streams already played by a sound clip of the group aren't added twice. One edit. Gives the sound clips,
    /// in stream order. Throws `noSound` when there is no sound, `outOfRange` when the media has one stream only.
    @discardableResult
    public mutating func separateAudioStreams(_ clipID: UUID) throws -> [Clip] {
        let group = try unlockedGroup(clipID)
        let main = tracks[group[0].track].clips[group[0].clip]
        guard let item = mediaItem(main.mediaID), hasSound(main) else { throw EditError.noSound }
        let count = item.audioStreamCount
        guard count > 1 else { throw EditError.outOfRange }
        return try transact { p in
            // The sound clip to copy: one of the group's on an audio track, else a picture playing its own sound.
            let sounds = try p.streamSiblings(of: clipID)
            guard let base = sounds.first.map({ p.tracks[$0.track].clips[$0.clip] }) else { throw EditError.noSound }
            let baseOnVideo = p.tracks[sounds[0].track].kind == .video
            var link = base.linkID
            if link == nil {
                link = UUID()
                for at in sounds { p.tracks[at.track].clips[at.clip].linkID = link }
            }
            var taken = Set<Int>()
            for at in sounds where !baseOnVideo {
                let s = p.tracks[at.track].clips[at.clip]
                if s.playsAllAudioStreams {
                    p.tracks[at.track].clips[at.clip].audioStream = nil
                    taken.insert(0)
                } else {
                    taken.insert(s.audioStreamIndex)
                }
            }
            let missing = (0..<count).filter { !taken.contains($0) }
            let placedTracks: [Int]
            if baseOnVideo {
                // A picture playing its own sound: it goes silent and its sound becomes clips (every stream).
                let at = sounds[0]
                p.tracks[at.track].clips[at.clip].muted = true
                p.tracks[at.track].clips[at.clip].audioEffects = []
                placedTracks = p.audioTracks(forStreams: missing.count, first: nil, freeOver: base.range)
            } else {
                // Below the group's lowest sound clip (that track itself is taken).
                let below = sounds.map(\.track).max()
                placedTracks = Array(p.audioTracks(forStreams: missing.count + 1, first: below, freeOver: base.range).dropFirst())
            }
            for (i, stream) in missing.enumerated() {
                var copy = base
                copy.id = UUID()
                copy.renewEffectIDs()
                copy.linkID = link
                copy.audioStream = stream == 0 ? nil : stream
                copy.transitionIn = nil
                copy.opacity = 1
                copy.transform = .identity
                copy.color = .identity
                copy.title = nil
                copy.effects = []
                copy.masks = []
                copy.blendMode = .normal
                copy.keyframes = ClipKeyframes(volume: base.keyframes.volume)
                copy.muted = false
                let t = placedTracks[i]
                p.tracks[t].clips.append(copy)
                p.tracks[t].clips.sort { $0.start < $1.start }
            }
            p.repairLinks()
            let all = p.linkedClips(of: base.id).filter { c in
                c.mediaID == base.mediaID && p.locate(c.id).map { p.tracks[$0.track].kind == .audio } == true
            }
            return all.sorted { $0.audioStreamIndex < $1.audioStreamIndex }
        }
    }

    // MARK: Checking

    func audioStreamProblems(_ clip: Clip, item: MediaItem) -> [String] {
        guard let stream = clip.audioStream else { return [] }
        if stream < Clip.allAudioStreams { return ["audio stream below -1"] }
        if stream > 0, item.audioStreams != nil, stream >= item.audioStreamCount { return ["audio stream the media doesn't have"] }
        return []
    }
}

extension Waveform {
    /// The shapes of several streams of one file drawn as one (a clip playing them all): at each point the lowest
    /// low and highest high of them (the outline of the mix, which can't be quieter than its loudest part). Streams
    /// at another sample rate than the first are left out. nil for none.
    public static func combined(_ waves: [Waveform]) -> Waveform? {
        guard let first = waves.first else { return nil }
        let same = waves.filter { $0.sampleRate == first.sampleRate }
        guard same.count > 1 else { return first }
        let levelCount = same.map(\.levels.count).min() ?? 0
        var levels: [Level] = []
        for l in 0..<levelCount {
            let parts = same.map { $0.levels[l] }
            guard parts.allSatisfy({ $0.samplesPerPeak == parts[0].samplesPerPeak }) else { break }
            let count = parts.map(\.low.count).max() ?? 0
            var low = [Int8](repeating: .max, count: count), high = [Int8](repeating: .min, count: count)
            for part in parts {
                for i in part.low.indices { low[i] = min(low[i], part.low[i]) }
                for i in part.high.indices { high[i] = max(high[i], part.high[i]) }
            }
            for i in 0..<count where low[i] > high[i] { low[i] = 0; high[i] = 0 }
            levels.append(Level(samplesPerPeak: parts[0].samplesPerPeak, low: low, high: high))
        }
        guard !levels.isEmpty else { return first }
        return Waveform(sampleRate: first.sampleRate, sampleCount: same.map(\.sampleCount).max() ?? 0, levels: levels)
    }
}
