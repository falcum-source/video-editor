import Foundation

// Transcripts and text-based editing (as Premiere's Text panel): each media file with speech gets a transcript, its
// words timed in the FILE's own time. The timeline's words are found by mapping every clip's piece of its file
// through the clip's timing (speed, ramps, reverse: `Clip.timelineTime(atSource:)`), so they follow every edit
// without being stored again.
//
// - Transcripts are kept beside the project (one file per media item, `Transcript.encoded()`), not in it: they are
//   large and nothing in them is undone. Text edits are ordinary timeline edits and are undone as such.
// - A clip's words are those of its piece of the file: a word counts when at least half of it is inside the piece.
// - The timeline's words come from clips whose sound plays: sound clips, and video clips that play their own sound
//   (a picture whose sound is a linked sound clip gives its words once, through that clip). Muted clips and freeze
//   frames are silent. Compound clips' content isn't looked into.

/// One word of a media file's transcript, timed in the file's own time.
public struct TranscriptWord: Hashable, Codable, Sendable {
    public var text: String
    public var start: Time
    public var duration: Time
    /// How sure the recogniser is, 0…1 (0 when it doesn't say).
    public var confidence: Double
    /// Who says it: an index into `Transcript.speakers`; nil when not known (Apple's recogniser doesn't tell).
    public var speaker: Int?
    /// A word explicitly left unassigned must stay unassigned during automatic grouping.
    public var speakerCleared: Bool? = nil

    public init(text: String, start: Time, duration: Time, confidence: Double = 1, speaker: Int? = nil) {
        self.text = text; self.start = start; self.duration = max(.zero, duration)
        self.confidence = confidence.isFinite ? min(max(confidence, 0), 1) : 0
        self.speaker = speaker
    }

    public var end: Time { start + duration }
    public var range: TimeRange { TimeRange(start: start, duration: duration) }

    private enum CodingKeys: String, CodingKey { case text, start, duration, confidence, speaker, speakerCleared }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(text: try c.decodeIfPresent(String.self, forKey: .text) ?? "",
                  start: try c.decodeIfPresent(Time.self, forKey: .start) ?? .zero,
                  duration: try c.decodeIfPresent(Time.self, forKey: .duration) ?? .zero,
                  confidence: try c.decodeIfPresent(Double.self, forKey: .confidence) ?? 0,
                  speaker: try c.decodeIfPresent(Int.self, forKey: .speaker))
        speakerCleared = try c.decodeIfPresent(Bool.self, forKey: .speakerCleared)
    }
}

/// A stretch said by one speaker, for showing the transcript in paragraphs.
public struct SpeakerTurn: Hashable, Sendable {
    /// Index into `Transcript.speakers`; nil when not known.
    public var speaker: Int?
    /// The words of the turn (indices into the word list it was made from).
    public var words: ClosedRange<Int>
}

/// Everything said in one media file.
public struct Transcript: Hashable, Codable, Sendable {
    public static let currentFormat = 1

    public var format: Int
    public var mediaID: UUID
    /// The language it was heard in, as a locale identifier ("en-US").
    public var locale: String
    /// In time order.
    public var words: [TranscriptWord]
    /// Speakers' names, for `TranscriptWord.speaker` (empty when not known).
    public var speakers: [String]

    public init(mediaID: UUID, locale: String, words: [TranscriptWord], speakers: [String] = []) {
        format = Transcript.currentFormat
        self.mediaID = mediaID; self.locale = locale; self.speakers = speakers
        self.words = words.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.start < $1.start }
    }

    /// From words heard by the speech recogniser (`TranscribedWord`, timed from the file's start).
    public init(mediaID: UUID, locale: String, heard: [TranscribedWord]) {
        self.init(mediaID: mediaID, locale: locale, words: heard.map {
            TranscriptWord(text: $0.text, start: $0.start, duration: $0.duration, confidence: $0.confidence)
        })
    }

    private enum CodingKeys: String, CodingKey { case format, mediaID, locale, words, speakers }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(mediaID: try c.decode(UUID.self, forKey: .mediaID),
                  locale: try c.decodeIfPresent(String.self, forKey: .locale) ?? "",
                  words: try c.decodeIfPresent([TranscriptWord].self, forKey: .words) ?? [],
                  speakers: try c.decodeIfPresent([String].self, forKey: .speakers) ?? [])
        format = try c.decodeIfPresent(Int.self, forKey: .format) ?? Transcript.currentFormat
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    /// nil for a file that isn't a transcript, or one written by a newer app.
    public static func decode(_ data: Data) -> Transcript? {
        guard let t = try? JSONDecoder().decode(Transcript.self, from: data), t.format <= currentFormat else { return nil }
        return t
    }

    /// The words as text, spaces between them.
    public var text: String { words.map(\.text).joined(separator: " ") }

    /// The part of the file a run of words covers, widened to whole frames and kept inside the file
    /// (`mediaLength`, when known). nil for an empty or out-of-range selection.
    public func sourceRange(words selection: ClosedRange<Int>, frameRate: FrameRate, mediaLength: Time? = nil) -> TimeRange? {
        guard selection.lowerBound >= 0, selection.upperBound < words.count else { return nil }
        let chosen = words[selection]
        guard let first = chosen.map(\.start).min(), let last = chosen.map(\.end).max() else { return nil }
        var start = max(.zero, frameRate.floor(first)), end = frameRate.ceil(last)
        if let mediaLength { end = min(end, mediaLength); start = min(start, mediaLength) }
        return end > start ? TimeRange(start: start, end: end) : nil
    }

    /// Runs of words by one speaker. With no speakers known, one turn per sentence-ending pause is not guessed:
    /// the whole transcript is one turn.
    public var turns: [SpeakerTurn] { Transcript.turns(words.map(\.speaker)) }

    static func turns(_ speakers: [Int?]) -> [SpeakerTurn] {
        var out: [SpeakerTurn] = []
        var from = 0
        for i in speakers.indices where i > 0 && speakers[i] != speakers[i - 1] {
            out.append(SpeakerTurn(speaker: speakers[from], words: from...(i - 1)))
            from = i
        }
        if !speakers.isEmpty { out.append(SpeakerTurn(speaker: speakers[from], words: from...(speakers.count - 1))) }
        return out
    }
}

/// A word as it is heard on the timeline: where it plays and which clip plays it.
public struct TimelineWord: Hashable, Sendable, Identifiable {
    public var text: String
    /// Where it is heard on the timeline (not snapped to frames).
    public var range: TimeRange
    public var clipID: UUID
    public var trackID: UUID
    public var mediaID: UUID
    /// The word's index in its media's transcript.
    public var index: Int
    public var confidence: Double
    public var speaker: Int?

    public var id: String { "\(clipID.uuidString)#\(index)" }
    public var start: Time { range.start }
    public var end: Time { range.end }
}

/// An earlier long word can end after many later ones. For each complete
/// block remember the furthest end so far, not just the last word's end.
/// A 10,800-word recording needs 168 times, shared across all of its cuts.
private struct TranscriptBlocks {
    private static let size = 64
    private var ends: [Time] = []

    init(_ words: [TranscriptWord]) {
        var latest = Time(flicks: .min)
        var previous = latest
        ends.reserveCapacity(words.count / Self.size)
        for (i, word) in words.enumerated() {
            let (end, overflow) = word.start.flicks.addingReportingOverflow(word.duration.flicks)
            // A caller can mutate a transcript after initialization. Keep
            // the original sequential scan, including its early stop.
            guard word.start >= previous, word.duration >= .zero, !overflow else {
                ends = []
                return
            }
            previous = word.start
            latest = max(latest, Time(flicks: end))
            if (i + 1).isMultiple(of: Self.size) { ends.append(latest) }
        }
    }

    func firstCandidate(at start: Time) -> Int {
        var lo = 0, hi = ends.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            // A zero-duration word exactly at the start must survive.
            if ends[mid] < start { lo = mid + 1 } else { hi = mid }
        }
        return lo * Self.size
    }
}

extension Clip {
    /// The words of a transcript this clip plays, timed on the timeline, in the order they are heard. A word counts
    /// when at least half of it (any of it, for a word of no length) is in the clip's piece of the file. None for a
    /// freeze frame.
    public func timelineWords(_ transcript: Transcript, trackID: UUID) -> [TimelineWord] {
        timelineWords(transcript, trackID: trackID, blocks: nil, includeFragments: false)
    }

    /// Censor review also needs a short syllable split onto a neighbouring clip.
    fileprivate func timelineWords(_ transcript: Transcript, trackID: UUID, blocks: TranscriptBlocks?,
                                   includeFragments: Bool) -> [TimelineWord] {
        guard !freeze, duration > .zero else { return [] }
        let piece = sourceRange
        var out: [TimelineWord] = []
        let first = blocks?.firstCandidate(at: piece.start) ?? 0
        for i in first..<transcript.words.count {
            let word = transcript.words[i]
            if word.start >= piece.end { break }
            let from = max(word.start, piece.start), to = min(word.end, piece.end)
            if word.duration > .zero {
                guard to > from, includeFragments || (to - from).flicks * 2 >= word.duration.flicks else { continue }
            } else {
                guard piece.contains(word.start) else { continue }
            }
            let a = timelineTime(atSource: from), b = timelineTime(atSource: to)
            let lo = min(a, b).clamped(start, end), hi = max(a, b).clamped(start, end)
            out.append(TimelineWord(text: word.text, range: TimeRange(start: lo, end: hi), clipID: id, trackID: trackID,
                                    mediaID: mediaID, index: i, confidence: word.confidence, speaker: word.speaker))
        }
        // A reversed clip plays its words last first.
        if reversed { out.sort { $0.start < $1.start } }
        return out
    }
}

extension Project {
    /// The clips whose words are on the timeline's transcript: clips whose sound plays (see Transcript.swift) and
    /// that aren't muted (a picture unlinked from its sound clip is muted, so its words aren't there twice); with
    /// `audibleOnly`, not on muted tracks either.
    public func transcribedClips(audibleOnly: Bool = false) -> [(clip: Clip, trackID: UUID)] {
        let sources = SpeechSources(self)
        var out: [(clip: Clip, trackID: UUID)] = []
        for track in tracks where !(audibleOnly && track.muted) {
            for clip in track.clips where clip.isEnabled && !clip.muted {
                guard sources.plays(clip, on: track.kind) else { continue }
                out.append((clip, track.id))
            }
        }
        return out
    }

    /// Every transcribed word on the timeline, in the order heard (ties: the higher track first, as in the track
    /// list). `transcripts` by media id; clips of media without one give no words.
    public func timelineWords(_ transcripts: [UUID: Transcript], audibleOnly: Bool = false) -> [TimelineWord] {
        timelineWords(transcripts, audibleOnly: audibleOnly, includeFragments: false)
    }

    func timelineWords(_ transcripts: [UUID: Transcript], audibleOnly: Bool, includeFragments: Bool) -> [TimelineWord] {
        var out: [TimelineWord] = []
        var seen = Set<UUID>()
        var indexes: [UUID: TranscriptBlocks] = [:]
        for (clip, trackID) in transcribedClips(audibleOnly: audibleOnly) {
            let id = clip.mediaID
            guard let transcript = transcripts[id] else { continue }
            if transcript.words.count >= 128, !seen.insert(id).inserted, indexes[id] == nil {
                indexes[id] = TranscriptBlocks(transcript.words)
            }
            out += clip.timelineWords(transcript, trackID: trackID, blocks: indexes[id],
                                      includeFragments: includeFragments)
        }
        let order = Dictionary(tracks.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        out.sort { a, b in
            if a.start != b.start { return a.start < b.start }
            if a.trackID != b.trackID { return (order[a.trackID] ?? 0) < (order[b.trackID] ?? 0) }
            return a.index < b.index
        }
        return out
    }

    /// The media files on the timeline with speech that have no transcript yet (by media id, in timeline order).
    public func untranscribedMedia(_ transcripts: [UUID: Transcript]) -> [UUID] {
        var out: [UUID] = []
        var seen = Set<UUID>()
        for (clip, _) in transcribedClips() where transcripts[clip.mediaID] == nil && seen.insert(clip.mediaID).inserted {
            out.append(clip.mediaID)
        }
        return out
    }

    /// The timeline stretch a run of words covers (indices into `words`), widened to whole frames: from the frame
    /// the first word starts in to the end of the frame the last word ends in. nil for an empty or out-of-range
    /// selection.
    public func timelineRange(of words: [TimelineWord], _ selection: ClosedRange<Int>) -> TimeRange? {
        guard selection.lowerBound >= 0, selection.upperBound < words.count else { return nil }
        let chosen = words[selection]
        guard let first = chosen.map(\.start).min(), let last = chosen.map(\.end).max() else { return nil }
        let rate = settings.frameRate
        let start = max(.zero, rate.floor(first)), end = rate.ceil(last)
        return end > start ? TimeRange(start: start, end: end) : nil
    }
}

// MARK: Searching

public enum TranscriptSearch {
    /// A word as it is compared: lower case, without accents and without punctuation around or inside it
    /// ("Don't," → "dont").
    public static func token(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// A search's words as tokens (empty ones dropped).
    public static func tokens(_ query: String) -> [String] {
        query.split(whereSeparator: { $0.isWhitespace }).map { token(String($0)) }.filter { !$0.isEmpty }
    }

    /// Where a search is found in a list of words: index runs, in order, not overlapping. One search word is found
    /// inside a word ("cat" in "concatenate"); with several, the first must end a word, the last start one and the
    /// others be whole words, so a phrase is found across word boundaries.
    public static func matches(_ query: String, in words: [String]) -> [ClosedRange<Int>] {
        let q = tokens(query)
        guard !q.isEmpty else { return [] }
        let w = words.map(token)
        var out: [ClosedRange<Int>] = []
        var i = 0
        while i + q.count <= w.count {
            var ok = true
            for (k, part) in q.enumerated() {
                let word = w[i + k]
                if q.count == 1 { ok = word.contains(part) }
                else if k == 0 { ok = word.hasSuffix(part) }
                else if k == q.count - 1 { ok = word.hasPrefix(part) }
                else { ok = word == part }
                if !ok { break }
            }
            if ok {
                out.append(i...(i + q.count - 1))
                i += q.count
            } else {
                i += 1
            }
        }
        return out
    }
}

extension Project {
    /// Where a search is said on the timeline: the stretches of the matching words (not snapped to frames), in
    /// time order. See `TranscriptSearch.matches` for how words are compared.
    public func searchTranscript(_ query: String, in words: [TimelineWord]) -> [TimeRange] {
        TranscriptSearch.matches(query, in: words.map(\.text)).compactMap { run in
            let chosen = words[run]
            guard let a = chosen.map(\.start).min(), let b = chosen.map(\.end).max() else { return nil }
            return TimeRange(start: a, end: b)
        }
    }
}
