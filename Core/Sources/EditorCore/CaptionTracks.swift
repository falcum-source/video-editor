import Foundation

// Working on captions already on the timeline: cutting them again with other rules (keeping typed fixes), who
// says each caption, a translated copy as a new captions track, and where swear words are said (for bleeps).
// Burned-in captions, SRT/WebVTT and the soft subtitle track are all read from the same title clips
// (SubtitleExport.swift), so whatever is cut here shows the same everywhere.

extension Project {
    /// The words of a text transcript on the timeline (`timelineWords`, from text-based editing), with their
    /// speakers, as caption words.
    public static func captionWords(_ words: [TimelineWord]) -> [TranscribedWord] {
        words.map {
            TranscribedWord(text: $0.text, start: $0.start, duration: $0.range.duration, confidence: $0.confidence,
                            speaker: $0.speaker)
        }
    }

    /// A text's words spread over a stretch by their length (a long word takes longer to say), each word its
    /// share of the time: for a translation or a typed caption, which have no heard timing.
    public static func wordsByLength(_ text: String, over range: TimeRange, speaker: Int? = nil) -> [TranscribedWord] {
        let tokens = TitleContent.wordRanges(in: text).map { String(text[$0]) }
        guard !tokens.isEmpty, range.duration > .zero else { return [] }
        // One for the space after each word, so short words still get a little time.
        let weights = tokens.map { Int64($0.count + 1) }
        let total = weights.reduce(0, +)
        var out: [TranscribedWord] = []
        var sum: Int64 = 0
        for (token, weight) in zip(tokens, weights) {
            // In doubles: a long stretch times many letters could overflow whole flicks.
            func at(_ part: Int64) -> Time {
                range.start + Time(flicks: Int64((Double(range.duration.flicks) * Double(part) / Double(total)).rounded(.down)))
            }
            let a = at(sum)
            sum += weight
            let b = sum == total ? range.end : at(sum)
            out.append(TranscribedWord(text: token, start: a, duration: max(.zero, b - a), confidence: 1, speaker: speaker))
        }
        return out
    }

    /// The title clips of a captions track (or any video track with titles), in time order.
    func captionClips(_ trackID: UUID) throws -> [Clip] {
        let t = try trackIndex(trackID)
        return tracks[t].clips.filter { $0.title != nil && mediaItem($0.mediaID)?.kind == .title }
    }

    /// The words a track's captions show, timed on the timeline, each with its clip: a title's own word timing
    /// where it still matches the text (with the text as it is now, so a fixed spelling or a masked word stays),
    /// else the text spread over the clip by length. Throws `noCaptionsOnTrack` when the track has no titles.
    public func captionTrackWords(trackID: UUID) throws -> [(word: TranscribedWord, clipID: UUID)] {
        let clips = try captionClips(trackID)
        guard !clips.isEmpty else { throw CaptionError.noCaptionsOnTrack }
        var out: [(word: TranscribedWord, clipID: UUID)] = []
        for clip in clips {
            guard let title = clip.title else { continue }
            let tokens = TitleContent.wordRanges(in: title.text).map { String(title.text[$0]) }
            guard !tokens.isEmpty else { continue }
            if title.words.count == tokens.count {
                for (token, w) in zip(tokens, title.words) {
                    let a = clip.timelineTime(atSource: w.start).clamped(clip.start, clip.end)
                    let b = clip.timelineTime(atSource: w.end).clamped(a, clip.end)
                    out.append((TranscribedWord(text: token, start: a, duration: b - a, speaker: w.speaker), clip.id))
                }
            } else {
                let speaker = Project.mainSpeaker(title.words.map {
                    TranscribedWord(text: $0.text, start: $0.start, duration: $0.duration, speaker: $0.speaker)
                })
                for w in Project.wordsByLength(title.text, over: clip.range, speaker: speaker) { out.append((w, clip.id)) }
            }
        }
        return out.sorted { $0.word.start < $1.word.start }
    }

    /// Cuts a track's captions again with other rules (mode, lines, words, timing, clean-up), in the same track:
    /// the words keep their timing and any fixes typed into the captions (see `captionTrackWords`). With
    /// `keepLooks`, each new caption keeps the look and place of the caption its first word was in (looks set one
    /// by one stay); otherwise it gets the style's (or its speaker's). Line breaks typed by hand are not kept.
    public mutating func resegmentCaptions(trackID: UUID, style: CaptionStyle, keepLooks: Bool = true) throws {
        let t = try trackIndex(trackID)
        guard !tracks[t].locked else { throw EditError.trackLocked }
        let words = try captionTrackWords(trackID: trackID)
        let clips = try captionClips(trackID)
        let captions = Project.timedCaptionLines(words.map(\.word), style: style, frameRate: settings.frameRate)
        guard !captions.isEmpty else { throw CaptionError.nothingToCaption }
        var owner: [Int64: UUID] = [:]
        for w in words where owner[w.word.start.flicks] == nil { owner[w.word.start.flicks] = w.clipID }
        let byID = Dictionary(uniqueKeysWithValues: clips.map { ($0.id, $0) })
        let kept: [(title: TitleContent, transform: ClipTransform)?] = captions.map { caption in
            guard keepLooks, let first = caption.words.first, let id = owner[first.start.flicks],
                  let clip = byID[id], let title = clip.title else { return nil }
            return (title, clip.transform)
        }
        try transact { p in
            let gone = Set(clips.map(\.id))
            for link in Set(p.tracks[t].clips.filter { gone.contains($0.id) }.compactMap(\.linkID)) { p.dissolveLink(link) }
            p.tracks[t].clips.removeAll { gone.contains($0.id) }
            try p.placeCaptions(captions, style: style, inTrack: trackID, kept: kept)
        }
    }

    /// Says who speaks in a caption (nil: nobody in particular): every word of it gets the speaker, and with a
    /// style the caption takes that speaker's look and place (`speakerStyles`). A caption with no word timing
    /// gets its words spread over it by length first.
    public mutating func setCaptionSpeaker(_ clipID: UUID, speaker: Int?, style: CaptionStyle? = nil) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        let clip = tracks[at.track].clips[at.clip]
        guard var title = clip.title, mediaItem(clip.mediaID)?.kind == .title else { throw LookError.notATitle }
        let tokens = TitleContent.wordRanges(in: title.text).map { String(title.text[$0]) }
        if title.words.count != tokens.count {
            // In the clip's own time (from its source start), as title words are.
            let own = TimeRange(start: clip.sourceStart, duration: clip.duration)
            title.words = Project.wordsByLength(title.text, over: own).map {
                TitleWord(text: $0.text, start: $0.start, duration: $0.duration, emphasis: TitleContent.isEmphatic($0.text))
            }
        }
        for i in title.words.indices { title.words[i].speaker = speaker }
        var transform = clip.transform
        if let style {
            let look = style.look(for: speaker)
            title = title.withLook(of: look.title)
            transform.y = look.y
            if let x = look.x { transform.x = x }
        }
        let content = title
        let place = transform
        try transact { p in
            try p.setTitle(clipID, content)
            let a = try p.located(clipID)
            p.tracks[a.track].clips[a.clip].transform = place
        }
    }

    /// A copy of a captions track in another language, as a new captions track on top ("Captions (fr)"): each
    /// caption with a translation (`translations` by the source clip's id) keeps its time, look and place; its
    /// words are timed by length over it (a translation has no heard timing) and keep its speaker. Lines are
    /// wrapped to `style`'s line length (a longer translation may take longer lines rather than lose words).
    /// Gives the new track's id.
    @discardableResult
    public mutating func addTranslatedCaptions(from trackID: UUID, translations: [UUID: String], language: String,
                                               style: CaptionStyle = CaptionStyle()) throws -> UUID {
        let clips = try captionClips(trackID)
        guard !clips.isEmpty else { throw CaptionError.noCaptionsOnTrack }
        let rules = style.rules
        var captions: [TimedCaption] = []
        var kept: [(title: TitleContent, transform: ClipTransform)?] = []
        for clip in clips {
            guard let title = clip.title, let raw = translations[clip.id] else { continue }
            let flat = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !flat.isEmpty else { continue }
            let speaker = Project.mainSpeaker(title.words.map {
                TranscribedWord(text: $0.text, start: $0.start, duration: $0.duration, speaker: $0.speaker)
            })
            let tokens = flat.split(separator: " ").map(String.init)
            var perLine = rules.perLine
            // Too long for the lines: longer lines rather than cut words.
            let chars = flat.count
            if Project.wrap(tokens, perLine: perLine).count > rules.lines {
                perLine = max(perLine, (chars + rules.lines - 1) / rules.lines + 4)
            }
            let text = Project.balanced(tokens, perLine: perLine, keepTogether: rules.keepTogether).joined(separator: "\n")
            captions.append(TimedCaption(text: text, range: clip.range,
                                         words: Project.wordsByLength(text, over: clip.range, speaker: speaker)))
            kept.append((title, clip.transform))
        }
        guard !captions.isEmpty else { throw CaptionError.nothingToCaption }
        let code = language.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = code.isEmpty ? "Captions" : "Captions (\(code))"
        return try transact { p in
            let id = p.addTrack(.video)
            let t = try p.trackIndex(id)
            p.tracks[t].name = name
            try p.placeCaptions(captions, style: style, inTrack: id, kept: kept)
            guard !p.tracks[t].clips.isEmpty else { throw CaptionError.nothingToCaption }
            return id
        }
    }

    /// Where a captions track's swear words are said, widened to whole frames, merged where they touch: for
    /// bleeps or markers. Masked words ("f***") count, so it works after the captions were cleaned.
    public func bleepRanges(trackID: UUID, cleanup: CaptionCleanup = CaptionCleanup()) throws -> [TimeRange] {
        let words = try captionTrackWords(trackID: trackID).map(\.word)
        var check = cleanup
        if check.profanity == .off { check.profanity = .mask }
        let rate = settings.frameRate
        var out: [TimeRange] = []
        for w in words where check.isProfane(w.text) || Project.isMasked(w.text) {
            let r = TimeRange(start: max(.zero, rate.floor(w.start)), end: max(rate.ceil(w.end), rate.floor(w.start) + rate.frame))
            if let last = out.last, r.start <= last.end {
                out[out.count - 1] = TimeRange(start: last.start, end: max(last.end, r.end))
            } else {
                out.append(r)
            }
        }
        return out
    }

    /// A word starred out by the profanity filter: letters (or none) followed by stars only.
    static func isMasked(_ word: String) -> Bool {
        let core = word.filter { $0.isLetter || $0.isNumber || $0 == "*" }
        guard let star = core.firstIndex(of: "*") else { return false }
        return core[star...].allSatisfy { $0 == "*" } && core.distance(from: core.startIndex, to: star) <= 1
            && core[star...].count >= 2
    }
}
