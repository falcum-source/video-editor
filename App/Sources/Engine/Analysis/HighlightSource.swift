import EditorCore
import Foundation

/// Route each cue by the recording's physical track order. A commentary
/// track can precede the game audio or be followed by voice chat.
struct HighlightRoute: Equatable, Sendable {
    let action: Int
    let voice: Int

    static func automatic(_ item: MediaItem, count: Int, selected: Int? = nil,
                          confirmed: [Int] = []) -> Int? {
        guard count > 0 else { return nil }
        let available = 0..<count
        let likely = item.likelyVoiceStreams.filter(available.contains)
        if let selected, likely.contains(selected) || (likely.isEmpty && selected > 0 && available.contains(selected)) {
            return selected
        }
        if confirmed.count == 1, let chosen = confirmed.first, available.contains(chosen) { return chosen }
        if let mic = item.audioStreams?.first(where: { stream in
            available.contains(stream.index) && SpeakerCapture.individualMic(channels: 0, name: stream.name)
        }) { return mic.index }
        return likely.first ?? count - 1
    }

    init?(item: MediaItem, count: Int, requested: Int?, confirmed: [Int] = []) {
        guard let voice = requested ?? Self.automatic(item, count: count, confirmed: confirmed),
              (0..<count).contains(voice) else { return nil }
        self.voice = voice
        // Preserve the mixed first track when chosen explicitly. If it is
        // the microphone itself, use the first non-voice track for action.
        let likely = item.likelyVoiceStreams
        let first = item.audioStream(0)
        let firstIsMic = SpeakerCapture.individualMic(channels: first?.channels ?? 0, name: first?.name)
        let label = first?.name?.lowercased() ?? ""
        let includesGame = ["game", "mix", "system", "desktop", "master"].contains(where: label.contains)
        let voiceOnly = firstIsMic || (first?.namedLikeVoice == true && !includesGame)
        let nonVoice = (1..<count).filter { !likely.contains($0) }
        let game = nonVoice.first { item.audioStream($0)?.name?.lowercased().contains("game") == true }
        action = voiceOnly ? game ?? nonVoice.first ?? 0 : 0
    }

    var separate: Int? { action == voice ? nil : voice }

    /// Keywords are scored from saved words, independently of voice excitement.
    /// A legacy transcript has no record of which tracks were heard.
    static func phraseSource(_ streams: [Int]?, count: Int) -> String {
        guard let streams, !streams.isEmpty, streams.allSatisfy((0..<max(0, count)).contains) else {
            return "Phrases use saved words. Their original tracks are unknown."
        }
        let numbers = streams.map { String($0 + 1) }.joined(separator: ", ")
        return "Phrases use saved words from " + (streams.count == 1 ? "track " : "tracks ") + numbers + "."
    }
}

/// The cache key already includes the file revision, physical track IDs and
/// action track. A different isolated mic does not invalidate the game audio.
/// Returning to the mix needs pitch features that action-only reads skip.
struct HighlightSoundPlan {
    let readAction: Bool
    let readVoice: Bool
    let matches: Bool

    init(route: HighlightRoute?, cached: HighlightSignals) {
        guard let route else {
            readAction = false
            readVoice = false
            matches = cached.audio == nil && cached.voice == nil && cached.voiceStream == nil
            return
        }
        let separate = route.separate
        readAction = cached.audio == nil || (separate == nil && cached.audio?.voiced.isEmpty == true)
        readVoice = separate != nil && (cached.voice == nil || cached.voiceStream != separate)
        matches = !readAction && !readVoice && cached.voiceStream == separate
            && (separate != nil || cached.voice == nil)
    }
}

/// Position decoded sound in the source's timebase. Concatenating buffers
/// silently shifts delayed microphones and recordings with an edit-list gap.
struct HighlightClock {
    private(set) var position = 0

    mutating func align(start: Double, frames: Int, rate: Double, length: Double)
        -> (gap: Int, samples: Range<Int>)? {
        guard start.isFinite, rate.isFinite, rate > 0, length.isFinite, length > 0, frames > 0,
              let limit = Int(exactly: (length * rate).rounded(.up)), limit < Int.max / 2,
              let offset = Int(exactly: (start * rate).rounded()), offset >= -limit,
              frames <= Int.max / 2 else { return nil }
        guard offset < limit else { return (0, 0..<0) }
        let gap = max(0, offset - position)
        let skip = min(frames, max(0, position - offset))
        let end = max(skip, min(frames, limit - offset))
        position += gap + end - skip
        return (gap, skip..<end)
    }
}

/// The selected occurrence and its source, not all uses of this recording.
/// Guard the actual tap too, since a system menu can outlive its view.
struct HighlightContext {
    let clip: Clip
    let media: MediaItem
    let path: [UUID]
    let rate: FrameRate
    let linked: [Clip]
    let transcript: Transcript?
    let savedStreams: [Int]?

    init?(clip: Clip, in project: Project, path: [UUID], transcript: Transcript?, savedStreams: [Int]? = nil) {
        guard project.clip(clip.id) == clip, !clip.freeze, let media = project.mediaItem(clip.mediaID) else { return nil }
        self.clip = clip
        self.media = media
        self.path = path
        self.rate = project.settings.frameRate
        self.linked = project.linkedClips(of: clip.id)
        self.transcript = transcript
        self.savedStreams = savedStreams
    }

    func matches(_ project: Project, path: [UUID], transcript: Transcript?, savedStreams: [Int]? = nil) -> Bool {
        self.path == path && self.savedStreams == savedStreams && self.transcript == transcript && rate == project.settings.frameRate &&
            project.clip(clip.id) == clip && project.linkedClips(of: clip.id) == linked &&
            Self.sameSource(media, project.mediaItem(clip.mediaID))
    }

    static func sameSource(_ item: MediaItem, _ current: MediaItem?) -> Bool {
        guard let current else { return false }
        return current.id == item.id && current.fileName == item.fileName && current.kind == item.kind
            && current.duration == item.duration && current.hasAudio == item.hasAudio
            && (item.audioStreams == nil || item.audioStreams == current.audioStreams)
    }
}
