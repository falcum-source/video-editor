import Foundation

// What automatic captions listen to. Game recordings often hold the voice on a sound track of its own (a
// microphone or voice chat, AudioStreams.swift), with the game's sound on another, much louder. Listening to the
// timeline's whole mix, the recogniser may hear the game and no words at all. So by default captions listen to the
// voice streams of such files (even where the timeline plays another of their streams), and the rest of the
// timeline as it plays; the user can also pick the tracks to listen to, or everything as it plays.

/// Which sound automatic captions listen to.
public enum CaptionAudioChoice: Hashable, Codable, Sendable {
    /// The voice streams of files that have them (named like a microphone or voice chat, or the mono tracks next
    /// to a stereo one), and everything else as the timeline plays it.
    case automatic
    /// The timeline's sound exactly as it plays.
    case everything
    /// Only these tracks (video tracks for the sound of videos playing their own), as they play, muted or not.
    case tracks([UUID])
}

/// A track with sound, for picking what captions listen to.
public struct CaptionAudioSource: Hashable, Sendable, Identifiable {
    public var id: UUID { trackID }
    public var trackID: UUID
    public var name: String
    public var kind: TrackKind
    /// It plays a voice stream, or its name says it is voice ("Mic", "Voice-over", "Dialogue").
    public var looksLikeVoice: Bool
    /// What streams play on it, for showing ("Track 2 · Mic · mono"); empty for one-stream files.
    public var streams: [String]

    public init(trackID: UUID, name: String, kind: TrackKind, looksLikeVoice: Bool, streams: [String]) {
        self.trackID = trackID; self.name = name; self.kind = kind; self.looksLikeVoice = looksLikeVoice
        self.streams = streams
    }
}

/// One lookup per speech pass. A timeline can contain thousands of silent
/// titles, each with a different media ID. Preserve mediaItem and locate's
/// first matches, including when examining a malformed imported timeline.
struct SpeechSources {
    private let media: [MediaItem]
    private var positions: [UUID: Int] = [:]
    private var firstTrack: [UUID: TrackKind] = [:]
    private var partners = Set<SoundPartner>()

    init(_ project: Project) {
        media = project.media
        for i in media.indices where positions[media[i].id] == nil {
            positions[media[i].id] = i
        }
        for track in project.tracks {
            for clip in track.clips {
                if firstTrack[clip.id] == nil { firstTrack[clip.id] = track.kind }
                if track.kind == .audio, let key = SoundPartner(clip) { partners.insert(key) }
            }
        }
    }

    func item(_ id: UUID) -> MediaItem? { positions[id].map { media[$0] } }

    func plays(_ clip: Clip, on track: TrackKind) -> Bool {
        guard Project.hasSound(clip, media: item(clip.mediaID)) else { return false }
        guard track == .video, let key = SoundPartner(clip), firstTrack[clip.id] == .video else { return true }
        return !partners.contains(key)
    }

    func soundingClips(on track: Track) -> [Clip] {
        track.clips.filter { plays($0, on: track.kind) }
    }
}

extension Project {
    /// The clips whose own sound is heard: those on audio tracks, and videos playing their own.
    func soundingClips(on track: Track) -> [Clip] {
        SpeechSources(self).soundingClips(on: track)
    }

    /// The tracks with sound on them, in timeline order, for a "listen to" picker.
    public func captionAudioSources() -> [CaptionAudioSource] {
        let sources = SpeechSources(self)
        return tracks.compactMap { track in
            let clips = sources.soundingClips(on: track)
            guard !clips.isEmpty else { return nil }
            var labels: [String] = []
            var voice = MediaAudioStream.voiceWords.contains { track.name.lowercased().contains($0) }
            for clip in clips {
                guard let item = sources.item(clip.mediaID), item.audioStreamCount > 1 else { continue }
                let plays = clip.audioStreams(of: item.audioStreamCount)
                if plays.contains(where: item.likelyVoiceStreams.contains) { voice = true }
                for s in plays {
                    let label = item.audioStream(s)?.label ?? "Track \(s + 1)"
                    if !labels.contains(label) { labels.append(label) }
                }
            }
            return CaptionAudioSource(trackID: track.id, name: track.name, kind: track.kind, looksLikeVoice: voice,
                                      streams: labels)
        }
    }

    /// Whether `.automatic` hears anything other than the timeline's mix (some file on it has voice streams).
    public var captionsPreferVoiceStreams: Bool {
        let sources = SpeechSources(self)
        return tracks.contains { track in
            track.clips.contains { sources.plays($0, on: track.kind) && sources.item($0.mediaID)?.likelyVoiceStreams.isEmpty == false }
        }
    }

    /// The timeline as captions should hear it: a copy to build the sound from, never saved.
    public func captionListening(_ choice: CaptionAudioChoice) -> Project {
        switch choice {
        case .everything:
            return self
        case .tracks(let ids):
            var p = self
            let wanted = Set(ids)
            for t in p.tracks.indices {
                p.tracks[t].solo = false
                p.tracks[t].muted = !wanted.contains(p.tracks[t].id)
                // Captions hear a chosen track even with its fader all the way down.
                if wanted.contains(p.tracks[t].id), p.tracks[t].volume <= 0 { p.tracks[t].volume = 1 }
            }
            return p
        case .automatic:
            return listeningToVoiceStreams()
        }
    }

    /// For each file with voice streams: its sound clips play only those (a clip playing another stream is
    /// silenced; one playing all of them, or the only one of its link group, plays the first voice stream, the
    /// others on extra tracks). Everything else as it plays.
    func listeningToVoiceStreams() -> Project {
        var p = self
        // The sounding clips of each file with voice streams, per link group (a lone clip is its own group).
        struct Member { var track: Int; var clip: Int }
        var groups: [String: [Member]] = [:]
        var order: [String] = []
        let sources = SpeechSources(self)
        for (t, track) in tracks.enumerated() {
            let sounding = Set(sources.soundingClips(on: track).map(\.id))
            for (c, clip) in track.clips.enumerated() where sounding.contains(clip.id) {
                guard let item = sources.item(clip.mediaID), !item.likelyVoiceStreams.isEmpty else { continue }
                let key = (clip.linkID ?? clip.id).uuidString + item.id.uuidString
                if groups[key] == nil { order.append(key) }
                groups[key, default: []].append(Member(track: t, clip: c))
            }
        }
        var extra: [Track] = []
        func addExtra(_ clip: Clip, stream: Int, like t: Int) {
            var copy = clip
            copy.id = UUID()
            copy.linkID = nil
            copy.groupID = nil
            copy.transitionIn = nil
            copy.muted = false
            copy.audioStream = stream == 0 ? nil : stream
            var track = Track(kind: .audio, name: "Voice \(extra.count + 1)", clips: [copy], muted: p.tracks[t].muted)
            track.volume = p.tracks[t].volume
            track.pan = p.tracks[t].pan
            track.solo = p.tracks[t].solo
            extra.append(track)
        }
        for key in order {
            guard let members = groups[key], let first = members.first else { continue }
            let firstClip = p.tracks[first.track].clips[first.clip]
            guard let item = sources.item(firstClip.mediaID) else { continue }
            let voice = item.likelyVoiceStreams, count = item.audioStreamCount
            let plays = members.map { p.tracks[$0.track].clips[$0.clip].audioStreams(of: count) }
            let voiceHeard = plays.joined().contains(where: voice.contains)
            for (i, m) in members.enumerated() {
                let clip = p.tracks[m.track].clips[m.clip]
                if clip.playsAllAudioStreams || (!voiceHeard && i == 0) {
                    // Plays the voice streams instead (those no other clip of the group plays): the first here,
                    // the others on tracks of their own.
                    let others = Set(plays.enumerated().filter { $0.offset != i }.flatMap(\.element))
                    let needed = voice.filter { !others.contains($0) }
                    guard let v = needed.first else {
                        p.tracks[m.track].clips[m.clip].muted = true
                        continue
                    }
                    p.tracks[m.track].clips[m.clip].audioStream = v == 0 ? nil : v
                    for more in needed.dropFirst() { addExtra(clip, stream: more, like: m.track) }
                } else if !plays[i].contains(where: voice.contains) {
                    p.tracks[m.track].clips[m.clip].muted = true
                }
            }
        }
        p.tracks += extra
        return p
    }
}
