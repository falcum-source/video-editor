import Foundation

/// One word heard in the timeline's sound, with when it is said (on the timeline).
public struct TranscribedWord: Hashable, Codable, Sendable {
    public var text: String
    public var start: Time
    public var duration: Time
    /// How sure the recogniser is, 0…1 (0 when it doesn't say).
    public var confidence: Double

    public init(text: String, start: Time, duration: Time, confidence: Double = 1) {
        self.text = text; self.start = start; self.duration = duration; self.confidence = confidence
    }

    public var end: Time { start + duration }
}

/// How spoken words are cut into captions and how the captions look.
public struct CaptionStyle: Hashable, Codable, Sendable {
    public var maxCharactersPerLine: Int
    public var maxLines: Int
    /// A caption stays at least this long (when the next one doesn't start sooner), so it can be read.
    public var minDuration: Time
    /// A caption never stays longer than this.
    public var maxDuration: Time
    /// A pause at least this long between two words starts a new caption.
    public var gapToSplit: Time
    /// The look of every caption; its text is replaced by the caption's words.
    public var title: TitleContent
    /// Where the captions sit: the title clips' `transform.y`, in frame heights down from the centre (a title is
    /// drawn in the middle of the frame, so 0.38 puts it near the bottom).
    public var verticalPosition: Double

    public init(maxCharactersPerLine: Int = 32, maxLines: Int = 2, minDuration: Time = Time(seconds: 0.8),
                maxDuration: Time = Time(seconds: 5), gapToSplit: Time = Time(seconds: 0.6),
                title: TitleContent = CaptionStyle.defaultTitle, verticalPosition: Double = 0.38) {
        self.maxCharactersPerLine = maxCharactersPerLine; self.maxLines = maxLines
        self.minDuration = minDuration; self.maxDuration = maxDuration; self.gapToSplit = gapToSplit
        self.title = title; self.verticalPosition = verticalPosition
    }

    /// White words, smaller than a title, on a see-through dark box.
    public static let defaultTitle = TitleContent(text: "", size: 0.055, color: .white, alignment: .center,
                                                  background: RGBA(0, 0, 0, 0.6))
}

/// A caption: its words (lines split by "\n") and when it shows on the timeline.
public typealias Caption = (text: String, range: TimeRange)

/// A caption with the heard words it was made of (timed on the timeline), so word-by-word styles follow the speech.
public struct TimedCaption: Hashable, Sendable {
    public var text: String
    public var range: TimeRange
    public var words: [TranscribedWord]
    public init(text: String, range: TimeRange, words: [TranscribedWord] = []) {
        self.text = text; self.range = range; self.words = words
    }
}

/// A ready-made caption look, for a style picker.
public struct CaptionPreset: Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var style: CaptionStyle
    public init(id: String, name: String, style: CaptionStyle) { self.id = id; self.name = name; self.style = style }
}

extension CaptionStyle {
    /// The same captions with another look: this style's cutting rules with `title` and `verticalPosition` of
    /// another (what a preset changes).
    public func withLook(of other: CaptionStyle) -> CaptionStyle {
        var out = self
        out.title = other.title
        out.verticalPosition = other.verticalPosition
        return out
    }

    private static func preset(_ id: String, _ name: String, verticalPosition: Double = 0.38, perLine: Int = 32,
                               maxLines: Int = 2, _ title: TitleContent) -> CaptionPreset {
        CaptionPreset(id: id, name: name, style: CaptionStyle(maxCharactersPerLine: perLine, maxLines: maxLines,
                                                              title: title, verticalPosition: verticalPosition))
    }

    private static let yellow = RGBA(1, 0.86, 0.1), softShadow = RGBA(0, 0, 0, 0.6)

    /// Ready-made looks, the plain one first. Each keeps the words and timing; only the look changes.
    public static let presets: [CaptionPreset] = [
        preset("clean", "Clean", TitleContent(
            text: "", size: 0.055, shadow: softShadow, shadowRadius: 0.2, shadowOffsetY: 0.05,
            animation: TitleAnimation(inStyle: .fade, outStyle: .fade, inDuration: Time(seconds: 0.15),
                                      outDuration: Time(seconds: 0.15)))),
        preset("boxed", "Boxed", TitleContent(
            text: "", size: 0.055, background: RGBA(0, 0, 0, 0.65), backgroundStyle: .box,
            animation: TitleAnimation(inStyle: .slideUp, outStyle: .fade, inDuration: Time(seconds: 0.2),
                                      outDuration: Time(seconds: 0.15)))),
        preset("pop", "Pop", perLine: 20, TitleContent(
            text: "", fontName: "AvenirNext-Heavy", size: 0.07, outline: .black, outlineWidth: 0.12,
            uppercase: true, highlight: yellow,
            animation: TitleAnimation(inStyle: .wordPop, outStyle: .fade, inDuration: Time(seconds: 0.2),
                                      outDuration: Time(seconds: 0.1)))),
        preset("karaoke", "Karaoke", TitleContent(
            text: "", fontName: "AvenirNext-Heavy", size: 0.06, outline: .black, outlineWidth: 0.1,
            shadow: softShadow, highlight: RGBA(0.2, 0.9, 0.45),
            animation: TitleAnimation(inStyle: .karaoke, outStyle: .fade, inDuration: Time(seconds: 0.15),
                                      outDuration: Time(seconds: 0.1)))),
        preset("wordBox", "Word box", perLine: 24, TitleContent(
            text: "", fontName: "AvenirNext-Heavy", size: 0.065, shadow: softShadow, uppercase: true,
            highlightBackground: RGBA(0.55, 0.25, 0.95),
            animation: TitleAnimation(inStyle: .scaleUp, outStyle: .fade, inDuration: Time(seconds: 0.15),
                                      outDuration: Time(seconds: 0.1)))),
        preset("boldOutline", "Bold outline", perLine: 20, TitleContent(
            text: "", fontName: "Futura-CondensedExtraBold", size: 0.085, outline: .black, outlineWidth: 0.16,
            uppercase: true,
            animation: TitleAnimation(inStyle: .pop, outStyle: .pop, inDuration: Time(seconds: 0.25),
                                      outDuration: Time(seconds: 0.15)))),
        preset("gamerPunch", "Gamer punch", perLine: 16, TitleContent(
            text: "", fontName: "Impact", size: 0.095, outline: .black, outlineWidth: 0.2,
            shadow: RGBA(0, 0, 0, 0.8), shadowRadius: 0.05, shadowOffsetX: 0.04, shadowOffsetY: 0.08,
            uppercase: true, emphasisColor: yellow,
            animation: TitleAnimation(inStyle: .punch, outStyle: .none, inDuration: Time(seconds: 0.12),
                                      outDuration: .zero))),
        preset("bounce", "Bounce", TitleContent(
            text: "", fontName: "AvenirNext-Heavy", size: 0.06, outline: .black, outlineWidth: 0.08,
            animation: TitleAnimation(inStyle: .bounce, outStyle: .slideDown, inDuration: Time(seconds: 0.45),
                                      outDuration: Time(seconds: 0.2)))),
        preset("typewriter", "Typewriter", TitleContent(
            text: "", fontName: "Menlo-Bold", size: 0.05, background: RGBA(0, 0, 0, 0.7), backgroundStyle: .box,
            animation: TitleAnimation(inStyle: .typewriter, outStyle: .fade, inDuration: Time(seconds: 1),
                                      outDuration: Time(seconds: 0.15)))),
        preset("neon", "Neon", TitleContent(
            text: "", fontName: "AvenirNext-DemiBold", size: 0.06, color: RGBA(1, 0.4, 0.9),
            shadow: RGBA(1, 0.2, 0.85), shadowRadius: 0.5, shadowOffsetY: 0, highlight: RGBA(0.4, 1, 1),
            animation: TitleAnimation(inStyle: .scaleUp, outStyle: .fade, inDuration: Time(seconds: 0.3),
                                      outDuration: Time(seconds: 0.2)))),
        preset("pill", "Pill", TitleContent(
            text: "", fontName: "AvenirNext-Heavy", size: 0.05, color: .black, background: .white,
            backgroundStyle: .pill,
            animation: TitleAnimation(inStyle: .pop, outStyle: .fade, inDuration: Time(seconds: 0.2),
                                      outDuration: Time(seconds: 0.15)))),
        preset("minimalLower", "Minimal lower", verticalPosition: 0.42, perLine: 42, maxLines: 1, TitleContent(
            text: "", fontName: "AvenirNext-DemiBold", size: 0.04, shadow: softShadow, shadowRadius: 0.25,
            shadowOffsetY: 0.04,
            animation: TitleAnimation(inStyle: .fade, outStyle: .fade, inDuration: Time(seconds: 0.2),
                                      outDuration: Time(seconds: 0.2)))),
    ]

    public static func preset(id: String) -> CaptionPreset? { presets.first { $0.id == id } }
}

/// A piece of the timeline's sound sent to the recogniser on its own (recognisers have a length limit). Pieces
/// overlap a little, so a word cut by a piece's edge is heard whole in the other piece.
public struct TranscriptionChunk: Hashable, Sendable {
    /// The stretch of the timeline sent.
    public var range: TimeRange
    /// The words kept from it: those whose middle falls here. The pieces' `owned` stretches touch and never overlap.
    public var owned: TimeRange
}

public enum CaptionError: Error, Equatable {
    case nothingToCaption
    /// `restyleCaptions` on a track with no title clips.
    case noCaptionsOnTrack
}

extension Project {
    /// The timeline cut into pieces of at most `maxLength`, each overlapping the next by `overlap`.
    public static func transcriptionChunks(duration: Time, maxLength: Time, overlap: Time) -> [TranscriptionChunk] {
        guard duration > .zero else { return [] }
        let maxLength = max(maxLength, Time(seconds: 1))
        let overlap = overlap.clamped(.zero, Time(flicks: maxLength.flicks / 2))
        let step = max(Time(flicks: 1), maxLength - overlap)
        var out: [TranscriptionChunk] = []
        var start = Time.zero
        while true {
            let end = min(duration, start + maxLength)
            let last = end >= duration
            // Each boundary is the middle of the overlap: at least half of it heard on either side.
            let ownedStart = out.last?.owned.end ?? .zero
            let ownedEnd = last ? Time(flicks: Int64.max / 4) : start + step + Time(flicks: overlap.flicks / 2)
            out.append(TranscriptionChunk(range: TimeRange(start: start, end: end),
                                          owned: TimeRange(start: ownedStart, end: ownedEnd)))
            if last { break }
            start += step
        }
        return out
    }

    /// The words of every piece on one timeline: `words` are timed from the start of their piece's sound. Each
    /// word is kept only by the piece that owns its middle.
    public static func mergeTranscriptions(_ pieces: [(chunk: TranscriptionChunk, words: [TranscribedWord])])
        -> [TranscribedWord] {
        var out: [TranscribedWord] = []
        for (chunk, words) in pieces {
            for var word in words {
                word.start += chunk.range.start
                let middle = word.start + Time(flicks: word.duration.flicks / 2)
                if chunk.owned.contains(middle) { out.append(word) }
            }
        }
        return out.sorted { $0.start < $1.start }
    }

    /// Words grouped into readable captions: a new caption after a pause, after the end of a sentence (or a comma
    /// once a line is full), when the words no longer fit in the lines, or when it would stay too long. On frames,
    /// in time order, never overlapping.
    public static func captionLines(_ words: [TranscribedWord], style: CaptionStyle = CaptionStyle(),
                                    frameRate: FrameRate) -> [Caption] {
        timedCaptionLines(words, style: style, frameRate: frameRate).map { (text: $0.text, range: $0.range) }
    }

    /// `captionLines`, each caption with the heard words it was made of.
    public static func timedCaptionLines(_ words: [TranscribedWord], style: CaptionStyle = CaptionStyle(),
                                         frameRate: FrameRate) -> [TimedCaption] {
        let perLine = max(1, style.maxCharactersPerLine), lines = max(1, style.maxLines)
        let words = cleaned(words)
        guard !words.isEmpty else { return [] }

        var groups: [[TranscribedWord]] = []
        var group: [TranscribedWord] = []
        for word in words {
            if let last = group.last {
                let text = group.map(\.text) + [word.text]
                let split = word.start - last.end >= style.gapToSplit
                    || endsSentence(last.text)
                    || (endsClause(last.text) && group.map(\.text).joined(separator: " ").count >= perLine)
                    || wrap(text, perLine: perLine).count > lines
                    || word.end - group[0].start > style.maxDuration
                if split { groups.append(group); group = [] }
            }
            group.append(word)
        }
        if !group.isEmpty { groups.append(group) }

        let frame = frameRate.frame
        let shortest = max(frame, frameRate.ceil(style.minDuration))
        let longest = max(frame, frameRate.floor(style.maxDuration))
        // Starts first, each at least a frame after the one before, so every caption gets a frame or more.
        var starts: [Time] = []
        for g in groups {
            let wanted = max(.zero, frameRate.snap(g[0].start))
            starts.append(starts.last.map { max(wanted, $0 + frame) } ?? wanted)
        }
        var out: [TimedCaption] = []
        for (i, g) in groups.enumerated() {
            let start = starts[i]
            var end = max(frameRate.snap(g[g.count - 1].end), start + shortest)
            end = min(end, start + longest)
            if i + 1 < starts.count { end = min(end, starts[i + 1]) }
            end = max(end, start + frame)
            out.append(TimedCaption(text: balanced(g.map(\.text), perLine: perLine).joined(separator: "\n"),
                                    range: TimeRange(start: start, end: end), words: g))
        }
        return out
    }

    /// Puts captions on the timeline: a new video track named "Captions" on top of the others, with each caption a
    /// title clip at its exact time (on frames), in the style's look and place. Gives the new track's id.
    @discardableResult
    public mutating func addCaptions(_ captions: [Caption], style: CaptionStyle = CaptionStyle()) throws -> UUID {
        try addCaptions(timed: captions.map { TimedCaption(text: $0.text, range: $0.range) }, style: style)
    }

    /// `addCaptions` with each caption's heard words kept on its title (`TitleContent.words`, timed from the
    /// clip's start), so word-by-word styles and the highlight follow the speech. Words typed with "!" or in
    /// capitals are marked as emphasised.
    @discardableResult
    public mutating func addCaptions(timed captions: [TimedCaption], style: CaptionStyle = CaptionStyle()) throws -> UUID {
        let rate = settings.frameRate
        let usable = captions.filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && rate.floor($0.range.duration) >= rate.frame && $0.range.end > .zero
        }
        guard !usable.isEmpty else { throw CaptionError.nothingToCaption }
        let trackID = addTrack(.video)
        let t = try trackIndex(trackID)
        tracks[t].name = "Captions"
        for caption in usable.sorted(by: { $0.range.start < $1.range.start }) {
            var content = style.title
            content.text = caption.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let start = max(.zero, rate.snap(caption.range.start))
            let end = rate.snap(caption.range.end)
            guard end > start else { continue }
            content.words = Project.titleWords(caption.words, for: content.text, clipStart: start)
            // Overwrite: a caption given over the one before cuts that one short, so nothing overlaps.
            let clip = try insertTitle(content, inTrack: trackID, at: start, duration: end - start, mode: .overwrite)
            if let c = tracks[t].clips.firstIndex(where: { $0.id == clip.id }) {
                tracks[t].clips[c].transform.y = style.verticalPosition.isFinite ? style.verticalPosition : 0
            }
        }
        return trackID
    }

    /// Gives every caption (title clip) on a track another look at once, keeping its words, timing and place
    /// across: the style's `title` look and `verticalPosition`. The captions are not cut again.
    public mutating func restyleCaptions(trackID: UUID, style: CaptionStyle) throws {
        let t = try trackIndex(trackID)
        guard !tracks[t].locked else { throw EditError.trackLocked }
        let titles = tracks[t].clips.indices.filter {
            tracks[t].clips[$0].title != nil && mediaItem(tracks[t].clips[$0].mediaID)?.kind == .title
        }
        guard !titles.isEmpty else { throw CaptionError.noCaptionsOnTrack }
        let look = style.title.clamped()
        let y = style.verticalPosition.isFinite ? style.verticalPosition : 0
        for c in titles {
            guard let title = tracks[t].clips[c].title else { continue }
            tracks[t].clips[c].title = title.withLook(of: look)
            tracks[t].clips[c].transform.y = y
        }
    }

    // MARK: Helpers

    /// The heard words of a caption as its title's word timing, one for each word of `text` (a heard word with a
    /// space in it shares its time between its parts). When the counts still differ (a word was cut over two
    /// lines), each drawn word takes the timing of the heard word at the same place along the caption.
    static func titleWords(_ heard: [TranscribedWord], for text: String, clipStart: Time) -> [TitleWord] {
        let tokens = TitleContent.wordRanges(in: text).map { String(text[$0]) }
        guard !tokens.isEmpty, !heard.isEmpty else { return [] }
        var parts: [TitleWord] = []
        for word in heard {
            let pieces = word.text.split(whereSeparator: \.isWhitespace)
            guard !pieces.isEmpty else { continue }
            let each = Time(flicks: word.duration.flicks / Int64(pieces.count))
            for (k, piece) in pieces.enumerated() {
                parts.append(TitleWord(text: String(piece), start: word.start + Time(flicks: each.flicks * Int64(k)) - clipStart,
                                       duration: each))
            }
        }
        guard !parts.isEmpty else { return [] }
        return tokens.enumerated().map { i, token in
            let part = parts.count == tokens.count ? parts[i] : parts[min(parts.count - 1, i * parts.count / tokens.count)]
            return TitleWord(text: token, start: max(.zero, part.start), duration: part.duration,
                             emphasis: TitleContent.isEmphatic(token))
        }
    }

    /// Words without blanks, in time order, never before zero, each ending by the time the next starts.
    static func cleaned(_ words: [TranscribedWord]) -> [TranscribedWord] {
        var out = words.compactMap { word -> TranscribedWord? in
            let text = word.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !text.isEmpty else { return nil }
            var w = word
            w.text = text
            if w.start < .zero { w.duration = max(.zero, w.end); w.start = .zero }
            w.duration = max(.zero, w.duration)
            return w
        }
        out.sort { $0.start < $1.start }
        for i in out.indices.dropLast() where out[i].end > out[i + 1].start {
            out[i].duration = out[i + 1].start - out[i].start
        }
        return out
    }

    static func endsSentence(_ word: String) -> Bool {
        guard let last = word.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’)]»")).last else { return false }
        return ".?!…。？！".contains(last)
    }

    static func endsClause(_ word: String) -> Bool {
        guard let last = word.last else { return false }
        return ",;:—，、；：".contains(last)
    }

    /// Words laid out in lines of at most `perLine` characters, filling each line before the next. A word longer
    /// than a line is cut over several lines.
    static func wrap(_ words: [String], perLine: Int) -> [String] {
        var lines: [String] = []
        var line = ""
        for word in words {
            var word = Substring(word)
            if line.isEmpty, word.count <= perLine { line = String(word); continue }
            if !line.isEmpty, line.count + 1 + word.count <= perLine { line += " " + word; continue }
            if !line.isEmpty { lines.append(line); line = "" }
            while word.count > perLine {
                lines.append(String(word.prefix(perLine)))
                word = word.dropFirst(perLine)
            }
            line = String(word)
        }
        if !line.isEmpty { lines.append(line) }
        return lines
    }

    /// Like `wrap`, but two lines are made about the same length (easier to read than a full line and a short one).
    static func balanced(_ words: [String], perLine: Int) -> [String] {
        let greedy = wrap(words, perLine: perLine)
        guard greedy.count == 2, words.count > 1 else { return greedy }
        var best = greedy
        var bestLongest = greedy.map(\.count).max() ?? 0
        for cut in 1..<words.count {
            let top = words[..<cut].joined(separator: " "), bottom = words[cut...].joined(separator: " ")
            guard top.count <= perLine, bottom.count <= perLine else { continue }
            let longest = max(top.count, bottom.count)
            if longest < bestLongest { best = [top, bottom]; bestLongest = longest }
        }
        return best
    }
}
