import Foundation

// Edits made from the transcript (Transcript.swift): deleting words ripples the timeline (as extract does with
// marks, Marks.swift), lifting them leaves a gap, and words chosen in a file's transcript are put on the timeline as
// a three-point edit. Filler words ("um", "uh"…) and long pauses are found from the words and the sound's loudness
// and removed together, as one edit.
//
// - Ranges are widened to whole frames (`FrameRate.floor` for starts, `ceil` for ends) before cutting, then
//   merged where they touch or overlap, and cut from the last to the first so the earlier ones keep their place.
// - The tracks cut: the chosen ones (every unlocked track when nil) and the tracks of clips linked to what is cut,
//   as lift and extract do; refused (`trackLocked`) when one of those is locked. Locked tracks are left alone.

extension Project {
    /// Ranges snapped outwards to frames, without empty ones, merged where they touch, in time order.
    public func normalizedCuts(_ ranges: [TimeRange]) -> [TimeRange] {
        let rate = settings.frameRate
        let snapped = ranges.compactMap { r -> TimeRange? in
            let a = max(.zero, rate.floor(r.start)), b = rate.ceil(r.end)
            return b > a ? TimeRange(start: a, end: b) : nil
        }.sorted { $0.start < $1.start }
        var out: [TimeRange] = []
        for r in snapped {
            if let last = out.last, r.start <= last.end {
                out[out.count - 1] = TimeRange(start: last.start, end: max(last.end, r.end))
            } else {
                out.append(r)
            }
        }
        return out
    }

    /// Removes stretches of the timeline and closes the gaps (a ripple delete, as `extract` does between the marks).
    /// Gives the stretches removed, in timeline time before the edit. Nothing changes when it throws.
    @discardableResult
    public mutating func extract(ranges: [TimeRange], tracks trackIDs: [UUID]? = nil) throws -> [TimeRange] {
        let cuts = normalizedCuts(ranges)
        guard !cuts.isEmpty else { throw EditError.outOfRange }
        try transact { p in
            for range in cuts.reversed() {
                let ts = try p.markedTracks(trackIDs, range)
                p.carve(tracks: ts.sorted(), range)
                try p.rippleShift(tracks: ts, from: range.end, by: .zero - range.duration)
            }
        }
        return cuts
    }

    /// Removes stretches of the timeline and leaves gaps (as `lift` does between the marks).
    @discardableResult
    public mutating func lift(ranges: [TimeRange], tracks trackIDs: [UUID]? = nil) throws -> [TimeRange] {
        let cuts = normalizedCuts(ranges)
        guard !cuts.isEmpty else { throw EditError.outOfRange }
        try transact { p in
            for range in cuts.reversed() {
                let ts = try p.markedTracks(trackIDs, range)
                p.carve(tracks: ts.sorted(), range)
            }
        }
        return cuts
    }

    /// Where a stretch of the timeline ends up after `cuts` (normalized, as `extract(ranges:)` gives them) are
    /// rippled out: for keeping the playhead or a selection on the same moment.
    public static func timeAfterCuts(_ time: Time, _ cuts: [TimeRange]) -> Time {
        var shift = Time.zero
        for cut in cuts {
            if time >= cut.end { shift += cut.duration } else if time > cut.start { shift += time - cut.start }
        }
        return time - shift
    }

    /// Puts a part of a media file (in the file's own time, e.g. `Transcript.sourceRange(words:frameRate:)`) on the
    /// timeline as a three-point edit (`sourceEdit`): at the timeline's in mark, else at `playhead`. The file's own
    /// source marks and the timeline's out mark are left as they were.
    @discardableResult
    public mutating func insertSourceRange(media mediaID: UUID, range: TimeRange, mode: SourceEditMode = .insert,
                                           at playhead: Time, videoTrack: UUID?, audioTrack: UUID?) throws -> [Clip] {
        guard let item = mediaItem(mediaID) else { throw EditError.noSuchMedia }
        guard item.kind == .video || item.kind == .audio else { throw EditError.wrongTrackKind }
        let rate = settings.frameRate
        let start = max(.zero, rate.floor(range.start)), end = min(item.duration, rate.ceil(range.end))
        guard end - start >= rate.frame else { throw EditError.outOfRange }
        return try transact { p in
            let keptSource = p.sourceMarks, keptOut = p.outPoint
            p.sourceMarks.removeAll { $0.mediaID == mediaID }
            p.sourceMarks.append(SourceMarks(mediaID: mediaID, inPoint: start, outPoint: end))
            // An out mark alone would place the words to end there; the words' own length is wanted.
            p.outPoint = nil
            let placed = try p.sourceEdit(media: mediaID, mode: mode, at: playhead, videoTrack: videoTrack,
                                          audioTrack: audioTrack)
            p.sourceMarks = keptSource
            p.outPoint = keptOut
            if let i = p.inPoint, let o = p.outPoint, o <= i { p.outPoint = nil }
            return placed
        }
    }
}

// MARK: Fillers and pauses

/// What "remove fillers and pauses" looks for.
public struct FillerSettings: Hashable, Codable, Sendable {
    /// The transcript's language ("en", "en-US"): picks the filler list.
    public var language: String
    /// Filler words and short phrases by language code ("en": ["um", "uh", "like", "you know"]). Compared as
    /// `TranscriptSearch.token`s, so case and punctuation don't matter.
    public var fillers: [String: [String]]
    public var removeFillers: Bool
    public var removePauses: Bool
    /// A silence at least this long between words is a pause.
    public var minPause: Time
    /// How much of each pause is kept (half at each side), so the speech doesn't run together.
    public var keepPause: Time
    /// Below this loudness (0…1 of full scale; 0.03 is about −30 dB) the sound counts as quiet, when the sound's
    /// shape is known: a pause is only cut where it is quiet.
    public var quietLevel: Double

    public init(language: String = "en", fillers: [String: [String]] = FillerSettings.defaultFillers,
                removeFillers: Bool = true, removePauses: Bool = true, minPause: Time = Time(seconds: 1),
                keepPause: Time = Time(seconds: 0.25), quietLevel: Double = 0.03) {
        self.language = language; self.fillers = fillers; self.removeFillers = removeFillers
        self.removePauses = removePauses; self.minPause = minPause; self.keepPause = keepPause
        self.quietLevel = quietLevel
    }

    private enum CodingKeys: String, CodingKey {
        case language, fillers, removeFillers, removePauses, minPause, keepPause, quietLevel
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = FillerSettings()
        self.init(language: try c.decodeIfPresent(String.self, forKey: .language) ?? d.language,
                  fillers: try c.decodeIfPresent([String: [String]].self, forKey: .fillers) ?? d.fillers,
                  removeFillers: try c.decodeIfPresent(Bool.self, forKey: .removeFillers) ?? d.removeFillers,
                  removePauses: try c.decodeIfPresent(Bool.self, forKey: .removePauses) ?? d.removePauses,
                  minPause: try c.decodeIfPresent(Time.self, forKey: .minPause) ?? d.minPause,
                  keepPause: try c.decodeIfPresent(Time.self, forKey: .keepPause) ?? d.keepPause,
                  quietLevel: try c.decodeIfPresent(Double.self, forKey: .quietLevel) ?? d.quietLevel)
    }

    /// Common fillers. "like" and "so" are words too: the preview lets them be unticked.
    public static let defaultFillers: [String: [String]] = [
        "en": ["um", "umm", "uh", "uhh", "uhm", "er", "erm", "ah", "hmm", "mm", "like", "you know", "i mean"],
        "nl": ["eh", "euh", "uh", "uhm", "ehm", "hm", "zeg maar", "weet je"],
        "fr": ["euh", "heu", "hum", "ben", "bah", "genre", "du coup"],
        "de": ["äh", "ähm", "öh", "öhm", "hm", "halt", "sozusagen"],
        "es": ["eh", "em", "este", "pues", "o sea", "bueno"],
        "it": ["ehm", "eh", "cioè", "tipo", "allora"],
        "pt": ["é", "ãh", "tipo", "né", "então"],
    ]

    /// The filler phrases for `language` (its own code first, then the part before "-" or "_"), as token lists,
    /// the longest first so "you know" wins over a one-word filler.
    public var phrases: [[String]] {
        let code = language.lowercased()
        let base = String(code.split(whereSeparator: { $0 == "-" || $0 == "_" }).first ?? "")
        let list = fillers[code] ?? fillers[language] ?? fillers[base] ?? []
        return list.map(TranscriptSearch.tokens).filter { !$0.isEmpty }.sorted { $0.count > $1.count }
    }
}

/// One stretch "remove fillers and pauses" would cut, for its preview.
public struct TranscriptCut: Hashable, Sendable, Identifiable {
    public enum Reason: String, Hashable, Sendable { case filler, pause }
    public var reason: Reason
    /// On the timeline, on whole frames.
    public var range: TimeRange
    /// The filler said (empty for a pause).
    public var text: String
    /// The words it covers (indices into the word list it was found in); nil for a pause.
    public var words: ClosedRange<Int>?
    public var id: String { "\(reason.rawValue)@\(range.start.flicks)" }
}

extension Project {
    /// The fillers and pauses in a list of timeline words (`timelineWords`), for a preview: in time order, not
    /// overlapping. `quiet`: the timeline's quiet stretches (`Waveform.quietStretches` mapped through the clips)
    /// when the sound's shape is known; a pause is then cut only where it is also quiet. Without words, the quiet
    /// stretches at least `minPause` long are the pauses.
    public func findFillers(in words: [TimelineWord], settings s: FillerSettings, quiet: [TimeRange]? = nil) -> [TranscriptCut] {
        let rate = settings.frameRate
        var out: [TranscriptCut] = []
        if s.removeFillers {
            let phrases = s.phrases
            let tokens = words.map { TranscriptSearch.token($0.text) }
            var i = 0
            while i < words.count {
                guard let phrase = phrases.first(where: { p in
                    i + p.count <= tokens.count && Array(tokens[i..<(i + p.count)]) == p
                }) else { i += 1; continue }
                let last = i + phrase.count - 1
                let from = words[i...last].map(\.start).min()!, to = words[i...last].map(\.end).max()!
                // Cut on frames without biting into the words either side.
                var a = rate.floor(from), b = rate.ceil(to)
                if i > 0 { a = max(a, min(rate.ceil(words[i - 1].end), rate.snap(from))) }
                if last + 1 < words.count { b = min(b, max(rate.floor(words[last + 1].start), rate.snap(to))) }
                if b > a {
                    out.append(TranscriptCut(reason: .filler, range: TimeRange(start: a, end: b),
                                             text: words[i...last].map(\.text).joined(separator: " "), words: i...last))
                }
                i = last + 1
            }
        }
        if s.removePauses, s.minPause > .zero {
            var gaps: [TimeRange] = []
            if words.isEmpty {
                gaps = (quiet ?? []).filter { $0.duration >= s.minPause }
            } else {
                var heardUntil = words[0].end
                for w in words.dropFirst() {
                    if w.start - heardUntil >= s.minPause { gaps.append(TimeRange(start: heardUntil, end: w.start)) }
                    heardUntil = max(heardUntil, w.end)
                }
                if let quiet {
                    gaps = gaps.flatMap { gap in
                        quiet.compactMap { q -> TimeRange? in
                            let a = max(gap.start, q.start), b = min(gap.end, q.end)
                            return b - a >= s.minPause ? TimeRange(start: a, end: b) : nil
                        }
                    }
                }
            }
            let keep = Time(flicks: max(0, s.keepPause.flicks) / 2)
            for gap in gaps {
                // Inwards to frames, so nothing said is cut.
                let a = rate.ceil(gap.start + keep), b = rate.floor(gap.end - keep)
                if b > a { out.append(TranscriptCut(reason: .pause, range: TimeRange(start: a, end: b), text: "", words: nil)) }
            }
        }
        out.sort { $0.range.start < $1.range.start }
        // A filler inside a pause found from the sound alone: the longer one stays.
        var kept: [TranscriptCut] = []
        for cut in out {
            if let last = kept.last, cut.range.overlaps(last.range) {
                if cut.range.duration > last.range.duration { kept[kept.count - 1] = cut }
            } else {
                kept.append(cut)
            }
        }
        return kept
    }

    /// Maps stretches of a media file (its own time) to the timeline through every clip of it whose sound plays
    /// (`transcribedClips`), in time order: for turning a file's quiet stretches into the timeline's.
    public func timelineRanges(ofMedia mediaID: UUID, _ ranges: [TimeRange]) -> [TimeRange] {
        var out: [TimeRange] = []
        for (clip, _) in transcribedClips() where clip.mediaID == mediaID {
            let piece = clip.sourceRange
            for r in ranges {
                let a = max(r.start, piece.start), b = min(r.end, piece.end)
                guard b > a else { continue }
                let x = clip.timelineTime(atSource: a), y = clip.timelineTime(atSource: b)
                let lo = min(x, y).clamped(clip.start, clip.end), hi = max(x, y).clamped(clip.start, clip.end)
                if hi > lo { out.append(TimeRange(start: lo, end: hi)) }
            }
        }
        return out.sorted { $0.start < $1.start }
    }

    /// Where the timeline is quiet: stretches quiet in every file transcribed there (by media id), intersected
    /// over the clips that play at the same time. `quietByMedia`: each file's quiet stretches in its own time.
    public func quietTimeline(_ quietByMedia: [UUID: [TimeRange]]) -> [TimeRange] {
        let clips = transcribedClips()
        guard !clips.isEmpty else { return [] }
        // Loud stretches of the timeline: every clip's piece minus its quiet parts.
        var loud: [TimeRange] = []
        for (clip, _) in clips {
            let quiet = timelineRanges(ofMedia: clip.mediaID, quietByMedia[clip.mediaID] ?? [])
                .filter { $0.overlaps(clip.range) }
            var cursor = clip.start
            for q in quiet where q.end > cursor {
                if q.start > cursor { loud.append(TimeRange(start: cursor, end: min(q.start, clip.end))) }
                cursor = max(cursor, q.end)
            }
            if cursor < clip.end { loud.append(TimeRange(start: cursor, end: clip.end)) }
        }
        loud.sort { $0.start < $1.start }
        var out: [TimeRange] = []
        var cursor = Time.zero
        for l in loud {
            if l.start > cursor { out.append(TimeRange(start: cursor, end: l.start)) }
            cursor = max(cursor, l.end)
        }
        if cursor < duration { out.append(TimeRange(start: cursor, end: duration)) }
        return out
    }
}

extension Waveform {
    /// The stretches of the sound quieter than `level` (0…1 of full scale) for at least `minLength`, in the sound's
    /// own time, read from the finest level.
    public func quietStretches(below level: Double, minLength: Time) -> [TimeRange] {
        guard let finest = levels.first, sampleRate > 0, !finest.low.isEmpty else { return [] }
        let limit = Int(min(max(level, 0), 1) * 127)
        let per = Double(finest.samplesPerPeak) / sampleRate
        var out: [TimeRange] = []
        var from: Int? = nil
        func close(_ to: Int) {
            guard let f = from else { return }
            let a = Time(seconds: Double(f) * per), b = min(duration, Time(seconds: Double(to) * per))
            if b - a >= minLength { out.append(TimeRange(start: a, end: b)) }
            from = nil
        }
        for i in finest.low.indices {
            let peak = max(abs(Int(finest.low[i])), abs(Int(finest.high[i])))
            if peak <= limit { if from == nil { from = i } } else { close(i) }
        }
        close(finest.low.count)
        return out
    }
}
