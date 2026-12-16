import Foundation

/// One word heard in the timeline's sound, with when it is said (on the timeline).
public struct TranscribedWord: Hashable, Codable, Sendable {
    public var text: String
    public var start: Time
    public var duration: Time
    /// How sure the recogniser is, 0…1 (0 when it doesn't say).
    public var confidence: Double
    /// Who says it (an index into the transcript's speakers); nil when not known.
    public var speaker: Int?

    public init(text: String, start: Time, duration: Time, confidence: Double = 1, speaker: Int? = nil) {
        self.text = text; self.start = start; self.duration = duration; self.confidence = confidence
        self.speaker = speaker
    }

    private enum CodingKeys: String, CodingKey { case text, start, duration, confidence, speaker }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(text: try c.decode(String.self, forKey: .text), start: try c.decode(Time.self, forKey: .start),
                  duration: try c.decode(Time.self, forKey: .duration),
                  confidence: try c.decodeIfPresent(Double.self, forKey: .confidence) ?? 1,
                  speaker: try c.decodeIfPresent(Int.self, forKey: .speaker))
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
    /// Full lines, short phrases or one word at a time (CaptionRules.swift).
    public var mode: CaptionMode
    /// At most this many words in a caption; 0 for no limit (`.shortPhrases` then shows 3).
    public var maxWordsPerCaption: Int
    /// A gap shorter than this between two captions is closed (the first stays up until the next), so the
    /// captions don't flicker off and on between words.
    public var closeGapsUnder: Time
    /// Never break inside a number ("20 kills", "5 million") or a name ("New York"), and avoid ending on "the".
    public var keepNamesAndNumbersTogether: Bool
    /// Swear words and filler sounds, in the captions only.
    public var cleanup: CaptionCleanup
    /// Per-speaker colour and place, for words with speakers.
    public var speakerStyles: [CaptionSpeakerStyle]
    /// Captions sit just above the speaker's head and follow it while it is on screen (each speaker style's
    /// `followPath`), and go back to `verticalPosition` when it isn't.
    public var followSpeaker: Bool

    public init(maxCharactersPerLine: Int = 32, maxLines: Int = 2, minDuration: Time = Time(seconds: 0.8),
                maxDuration: Time = Time(seconds: 5), gapToSplit: Time = Time(seconds: 0.6),
                title: TitleContent = CaptionStyle.defaultTitle, verticalPosition: Double = 0.38,
                mode: CaptionMode = .lines, maxWordsPerCaption: Int = 0, closeGapsUnder: Time = Time(seconds: 0.25),
                keepNamesAndNumbersTogether: Bool = true, cleanup: CaptionCleanup = CaptionCleanup(),
                speakerStyles: [CaptionSpeakerStyle] = [], followSpeaker: Bool = false) {
        self.maxCharactersPerLine = maxCharactersPerLine; self.maxLines = maxLines
        self.minDuration = minDuration; self.maxDuration = maxDuration; self.gapToSplit = gapToSplit
        self.title = title; self.verticalPosition = verticalPosition
        self.mode = mode; self.maxWordsPerCaption = maxWordsPerCaption; self.closeGapsUnder = closeGapsUnder
        self.keepNamesAndNumbersTogether = keepNamesAndNumbersTogether; self.cleanup = cleanup
        self.speakerStyles = speakerStyles; self.followSpeaker = followSpeaker
    }

    private enum CodingKeys: String, CodingKey {
        case maxCharactersPerLine, maxLines, minDuration, maxDuration, gapToSplit, title, verticalPosition
        case mode, maxWordsPerCaption, closeGapsUnder, keepNamesAndNumbersTogether, cleanup, speakerStyles
        case followSpeaker
    }

    // Styles saved before the newer rules open with their defaults.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CaptionStyle()
        self.init(maxCharactersPerLine: try c.decodeIfPresent(Int.self, forKey: .maxCharactersPerLine) ?? d.maxCharactersPerLine,
                  maxLines: try c.decodeIfPresent(Int.self, forKey: .maxLines) ?? d.maxLines,
                  minDuration: try c.decodeIfPresent(Time.self, forKey: .minDuration) ?? d.minDuration,
                  maxDuration: try c.decodeIfPresent(Time.self, forKey: .maxDuration) ?? d.maxDuration,
                  gapToSplit: try c.decodeIfPresent(Time.self, forKey: .gapToSplit) ?? d.gapToSplit,
                  title: try c.decodeIfPresent(TitleContent.self, forKey: .title) ?? d.title,
                  verticalPosition: try c.decodeIfPresent(Double.self, forKey: .verticalPosition) ?? d.verticalPosition,
                  mode: (try? c.decodeIfPresent(CaptionMode.self, forKey: .mode)) ?? d.mode,
                  maxWordsPerCaption: try c.decodeIfPresent(Int.self, forKey: .maxWordsPerCaption) ?? d.maxWordsPerCaption,
                  closeGapsUnder: try c.decodeIfPresent(Time.self, forKey: .closeGapsUnder) ?? d.closeGapsUnder,
                  keepNamesAndNumbersTogether: try c.decodeIfPresent(Bool.self, forKey: .keepNamesAndNumbersTogether)
                      ?? d.keepNamesAndNumbersTogether,
                  cleanup: try c.decodeIfPresent(CaptionCleanup.self, forKey: .cleanup) ?? d.cleanup,
                  speakerStyles: try c.decodeIfPresent([CaptionSpeakerStyle].self, forKey: .speakerStyles) ?? [],
                  followSpeaker: try c.decodeIfPresent(Bool.self, forKey: .followSpeaker) ?? false)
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
    /// another (what a preset changes). Mode, clean-up and speakers stay this style's.
    public func withLook(of other: CaptionStyle) -> CaptionStyle {
        var out = self
        out.title = other.title
        out.verticalPosition = other.verticalPosition
        return out
    }

    /// The same look with another way of cutting: `.shortPhrases` and `.singleWord` also get one line (CapCut's
    /// look); `.lines` keeps the lines set.
    public func withMode(_ mode: CaptionMode) -> CaptionStyle {
        var out = self
        out.mode = mode
        if mode != .lines { out.maxLines = 1 }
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
        gameDialogue,
    ]

    /// The speakers' outline colours in the game-dialogue look, in order: red, cyan, then yellow, green, purple,
    /// orange.
    public static let speakerOutlines: [RGBA] = [RGBA(0.878, 0.063, 0.118), RGBA(0.098, 0.784, 0.902), RGBA(1, 0.82, 0.1),
                                                 RGBA(0.2, 0.8, 0.25), RGBA(0.6, 0.3, 0.95), RGBA(1, 0.5, 0.1)]

    /// The owner's reference style (docs/captions-reference-style.md): heavy white capitals, an outline in the
    /// speaker's colour with a darker solid offset shadow, a glow for cyan, a soft dark shadow, snapping in word by
    /// word, one to three words on one line, following the speaker.
    public static let gameDialogue = CaptionPreset(id: "gameDialogue", name: "Game dialogue", style: CaptionStyle(
        maxCharactersPerLine: 24, maxLines: 1, minDuration: Time(seconds: 0.5), gapToSplit: Time(seconds: 0.5),
        title: TitleContent(
            text: "", fontName: "AvenirNext-Heavy", size: 0.055, backgroundStyle: .none,
            outline: speakerOutlines[0], outlineWidth: 0.07, shadow: RGBA(0, 0, 0, 0.55), shadowRadius: 0.3,
            shadowOffsetX: 0.02, shadowOffsetY: 0.08, uppercase: true,
            animation: TitleAnimation(inStyle: .wordSnap, outStyle: .fade, inDuration: Time(seconds: 0.04),
                                      outDuration: Time(seconds: 0.25)),
            extrude: CaptionSpeakerStyle.extrusion(of: speakerOutlines[0])),
        verticalPosition: 0.3, mode: .shortPhrases, maxWordsPerCaption: 3, closeGapsUnder: Time(seconds: 0.5),
        speakerStyles: speakerOutlines.enumerated().map { n, c in
            CaptionSpeakerStyle(speaker: n, outline: c, glow: n == 1 ? c : nil)
        },
        followSpeaker: true))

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
    /// once a line is full), when the speaker changes, and when the words no longer fit (lines, words for the
    /// mode) or it would stay too long; then it ends at the best place near there (punctuation, a pause, never
    /// inside a number or a name). Filler sounds and swear words are cleaned first (`style.cleanup`). On frames,
    /// in time order, never overlapping; a short gap between two is closed (`closeGapsUnder`).
    public static func captionLines(_ words: [TranscribedWord], style: CaptionStyle = CaptionStyle(),
                                    frameRate: FrameRate) -> [Caption] {
        timedCaptionLines(words, style: style, frameRate: frameRate).map { (text: $0.text, range: $0.range) }
    }

    /// `captionLines`, each caption with the heard words it was made of (as shown: cleaned).
    public static func timedCaptionLines(_ words: [TranscribedWord], style: CaptionStyle = CaptionStyle(),
                                         frameRate: FrameRate) -> [TimedCaption] {
        let r = style.rules
        let words = cleanedCaptionWords(cleaned(words), cleanup: style.cleanup)
        guard !words.isEmpty else { return [] }
        let groups = segment(words, rules: r)

        let frame = frameRate.frame
        let shortest = max(frame, frameRate.ceil(r.minDuration))
        let longest = max(frame, frameRate.floor(r.maxDuration))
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
            if i + 1 < starts.count {
                let next = starts[i + 1]
                if next > end, next - end < r.closeGaps { end = min(next, start + longest) }
                end = min(end, next)
            }
            end = max(end, start + frame)
            out.append(TimedCaption(text: balanced(g.map(\.text), perLine: r.perLine, keepTogether: r.keepTogether)
                                        .joined(separator: "\n"),
                                    range: TimeRange(start: start, end: end), words: g))
        }
        return out
    }

    /// Clean words cut into captions' groups (see `timedCaptionLines`).
    static func segment(_ words: [TranscribedWord], rules r: CaptionRules) -> [[TranscribedWord]] {
        func fits(_ g: [TranscribedWord]) -> Bool {
            g.count <= r.maxWords && wrap(g.map(\.text), perLine: r.perLine).count <= r.lines
                && (g.count == 1 || g[g.count - 1].end - g[0].start <= r.maxDuration)
        }
        var groups: [[TranscribedWord]] = []
        var group: [TranscribedWord] = []
        for word in words {
            guard let last = group.last else { group = [word]; continue }
            let hard = word.start - last.end >= r.gapToSplit
                || endsSentence(last.text)
                || last.speaker != word.speaker
                || (endsClause(last.text) && group.map(\.text).joined(separator: " ").count >= r.perLine)
            if hard { groups.append(group); group = [word]; continue }
            let candidate = group + [word]
            if fits(candidate) { group = candidate; continue }
            let k = bestBreak(group, next: word, rules: r, before: groups.last?.last)
            groups.append(Array(group[..<k]))
            let tail = Array(group[k...]) + [word]
            if fits(tail) {
                group = tail
            } else {
                if k < group.count { groups.append(Array(group[k...])) }
                group = [word]
            }
        }
        if !group.isEmpty { groups.append(group) }
        return groups
    }

    /// Puts captions on the timeline: a new video track named "Captions" on top of the others, with each caption a
    /// title clip at its exact time (on frames), in the style's look and place. Gives the new track's id.
    @discardableResult
    public mutating func addCaptions(_ captions: [Caption], style: CaptionStyle = CaptionStyle()) throws -> UUID {
        try addCaptions(timed: captions.map { TimedCaption(text: $0.text, range: $0.range) }, style: style)
    }

    /// `addCaptions` with each caption's heard words kept on its title (`TitleContent.words`, timed from the
    /// clip's start), so word-by-word styles and the highlight follow the speech. Words typed with "!" or in
    /// capitals are marked as emphasised. Captions whose words have a speaker get that speaker's look and place
    /// (`style.speakerStyles`).
    @discardableResult
    public mutating func addCaptions(timed captions: [TimedCaption], style: CaptionStyle = CaptionStyle(),
                                     name: String = "Captions") throws -> UUID {
        let rate = settings.frameRate
        guard captions.contains(where: { Project.isUsable($0, rate) }) else { throw CaptionError.nothingToCaption }
        return try transact { p in
            let trackID = p.addTrack(.video)
            let t = try p.trackIndex(trackID)
            p.tracks[t].name = name
            try p.placeCaptions(captions, style: style, inTrack: trackID)
            guard !p.tracks[t].clips.isEmpty else { throw CaptionError.nothingToCaption }
            return trackID
        }
    }

    static func isUsable(_ caption: TimedCaption, _ rate: FrameRate) -> Bool {
        !caption.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && rate.floor(caption.range.duration) >= rate.frame && caption.range.end > .zero
    }

    /// Puts captions as title clips on a video track (over what is there), each in its speaker's look, or in
    /// `kept[i]` (a look and place kept from before) when given.
    mutating func placeCaptions(_ captions: [TimedCaption], style: CaptionStyle, inTrack trackID: UUID,
                                kept: [(title: TitleContent, transform: ClipTransform)?] = []) throws {
        let rate = settings.frameRate
        let t = try trackIndex(trackID)
        let order = captions.indices.sorted { captions[$0].range.start < captions[$1].range.start }
        for i in order {
            let caption = captions[i]
            guard Project.isUsable(caption, rate) else { continue }
            let speaker = Project.mainSpeaker(caption.words)
            let look = style.look(for: speaker)
            let keep = i < kept.count ? kept[i] : nil
            var content = keep?.title ?? look.title
            content.text = caption.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let start = max(.zero, rate.snap(caption.range.start))
            let end = rate.snap(caption.range.end)
            guard end > start else { continue }
            content.words = Project.titleWords(caption.words, for: content.text, clipStart: start)
            // Overwrite: a caption given over the one before cuts that one short, so nothing overlaps.
            let clip = try insertTitle(content, inTrack: trackID, at: start, duration: end - start, mode: .overwrite)
            if let c = tracks[t].clips.lastIndex(where: { $0.id == clip.id }) {
                if let keep {
                    tracks[t].clips[c].transform = keep.transform
                } else {
                    tracks[t].clips[c].transform.y = look.y.isFinite ? look.y : 0
                    if let x = look.x, x.isFinite { tracks[t].clips[c].transform.x = x }
                }
            }
        }
    }

    /// The speaker of most of the words (the first of equals); nil when none is known.
    static func mainSpeaker(_ words: [TranscribedWord]) -> Int? {
        var counts: [Int: Int] = [:]
        var first: [Int] = []
        for w in words { if let s = w.speaker { if counts[s] == nil { first.append(s) }; counts[s, default: 0] += 1 } }
        var best: Int?
        for s in first where best.map({ counts[s, default: 0] > counts[$0, default: 0] }) ?? true { best = s }
        return best
    }

    /// Gives every caption (title clip) on a track another look at once, keeping its words, timing and place
    /// across: the style's `title` look and `verticalPosition`, or its speaker's (`speakerStyles`, for captions
    /// whose words have a speaker). The captions are not cut again.
    public mutating func restyleCaptions(trackID: UUID, style: CaptionStyle) throws {
        let t = try trackIndex(trackID)
        guard !tracks[t].locked else { throw EditError.trackLocked }
        let titles = tracks[t].clips.indices.filter {
            tracks[t].clips[$0].title != nil && mediaItem(tracks[t].clips[$0].mediaID)?.kind == .title
        }
        guard !titles.isEmpty else { throw CaptionError.noCaptionsOnTrack }
        for c in titles {
            guard let title = tracks[t].clips[c].title else { continue }
            let speaker = Project.mainSpeaker(title.words.map {
                TranscribedWord(text: $0.text, start: $0.start, duration: $0.duration, speaker: $0.speaker)
            })
            let look = style.look(for: speaker)
            tracks[t].clips[c].title = title.withLook(of: look.title.clamped())
            tracks[t].clips[c].transform.y = look.y
            if let x = look.x { tracks[t].clips[c].transform.x = x }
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
                                       duration: each, speaker: word.speaker))
            }
        }
        guard !parts.isEmpty else { return [] }
        return tokens.enumerated().map { i, token in
            let part = parts.count == tokens.count ? parts[i] : parts[min(parts.count - 1, i * parts.count / tokens.count)]
            return TitleWord(text: token, start: max(.zero, part.start), duration: part.duration,
                             emphasis: TitleContent.isEmphatic(token), speaker: part.speaker)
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
    /// With `keepTogether`, the line break also avoids splitting a number or a name and prefers punctuation.
    static func balanced(_ words: [String], perLine: Int, keepTogether: Bool = false) -> [String] {
        let greedy = wrap(words, perLine: perLine)
        guard greedy.count == 2, words.count > 1 else { return greedy }
        var best = greedy
        var bestCost = Double.infinity
        for cut in 1..<words.count {
            let top = words[..<cut].joined(separator: " "), bottom = words[cut...].joined(separator: " ")
            guard top.count <= perLine, bottom.count <= perLine else { continue }
            var cost = Double(max(top.count, bottom.count))
            if keepTogether {
                // In characters: a broken name costs about a line's worth, a comma saves a few.
                let a = words[cut - 1]
                cost += breakCost(a, words[cut], before: cut >= 2 ? words[cut - 2] : nil) * Double(perLine) / 4
                if endsClause(a) || endsSentence(a) { cost -= 3 }
            }
            if cost < bestCost { best = [top, bottom]; bestCost = cost }
        }
        return best
    }
}
