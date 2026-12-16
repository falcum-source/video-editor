import Foundation

// The rules auto captions are cut and cleaned by, beyond line length (Captions.swift): CapCut-style modes (a few
// words or one word at a time), where a caption may break (not inside a number or a name, preferably at
// punctuation or a pause), closing short gaps, per-speaker colours and places, and a captions-only clean-up
// (swear words masked, filler sounds dropped). The video is never cut here: removing fillers from the timeline is
// `findFillers` (TranscriptEdits.swift).

/// How much is shown at once.
public enum CaptionMode: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Full captions of up to `maxLines` lines (subtitles, Premiere's default).
    case lines
    /// A few words at a time on one line (`maxWordsPerCaption`, 3 when 0): the short-form social look.
    case shortPhrases
    /// One word at a time.
    case singleWord

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .lines: return "Lines"
        case .shortPhrases: return "Short phrases"
        case .singleWord: return "One word at a time"
        }
    }
}

/// How swear words show in captions.
public enum ProfanityFilter: String, Codable, CaseIterable, Sendable, Identifiable {
    case off
    /// The first letter kept, the rest stars ("f***").
    case mask
    /// Every letter a star ("****").
    case hide

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .off: return "Off"
        case .mask: return "Mask (f***)"
        case .hide: return "Hide (****)"
        }
    }
}

/// A clean-up of the captions' words only (the sound and the video stay as they are).
public struct CaptionCleanup: Hashable, Codable, Sendable {
    /// The speech's language ("en", "nl-BE"): picks the filler list. Empty: English.
    public var language: String
    /// Leave out filler sounds ("um", "uh"…): `fillers`, else `defaultFillers` for the language.
    public var removeFillers: Bool
    /// The user's own filler list (words or short phrases, e.g. adding "like" or "you know"); nil for the default.
    public var fillers: [String]?
    public var profanity: ProfanityFilter
    /// More words to treat as swear words. A trailing "*" matches the start of a word ("frick*"), "*…*" anywhere
    /// in it.
    public var extraProfanity: [String]
    /// Words never masked, even when a list has them.
    public var allowedWords: [String]

    public init(language: String = "", removeFillers: Bool = false, fillers: [String]? = nil,
                profanity: ProfanityFilter = .off, extraProfanity: [String] = [], allowedWords: [String] = []) {
        self.language = language; self.removeFillers = removeFillers; self.fillers = fillers
        self.profanity = profanity; self.extraProfanity = extraProfanity; self.allowedWords = allowedWords
    }

    private enum CodingKeys: String, CodingKey {
        case language, removeFillers, fillers, profanity, extraProfanity, allowedWords
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(language: try c.decodeIfPresent(String.self, forKey: .language) ?? "",
                  removeFillers: try c.decodeIfPresent(Bool.self, forKey: .removeFillers) ?? false,
                  fillers: try c.decodeIfPresent([String].self, forKey: .fillers),
                  profanity: (try? c.decodeIfPresent(ProfanityFilter.self, forKey: .profanity)) ?? .off,
                  extraProfanity: try c.decodeIfPresent([String].self, forKey: .extraProfanity) ?? [],
                  allowedWords: try c.decodeIfPresent([String].self, forKey: .allowedWords) ?? [])
    }

    /// Nothing is changed.
    public var isOff: Bool { !removeFillers && profanity == .off }

    /// Filler sounds that are never words, by language. Real words that are often fillers ("like", "so", "you
    /// know") are left to the user's own list: in captions they usually mean something.
    public static let defaultFillers: [String: [String]] = [
        "en": ["um", "umm", "uh", "uhh", "uhm", "er", "erm", "hmm", "mm", "mhm"],
        "nl": ["eh", "euh", "uh", "uhm", "ehm", "hm", "hmm"],
        "fr": ["euh", "heu", "hum", "hmm"],
        "de": ["äh", "ähm", "öh", "öhm", "hm", "hmm"],
        "es": ["eh", "em", "ehm", "mmm"],
        "it": ["ehm", "eh", "mmm"],
        "pt": ["ãh", "hum", "hmm"],
    ]

    /// Common swear words of several languages. All lists are used whatever the language (gamers mix them);
    /// "*" as in `extraProfanity`.
    public static let defaultProfanity: [String] = [
        // English
        "*fuck*", "shit*", "bullshit*", "bitch*", "cunt*", "asshole*", "arsehole*", "ass", "dick", "dicks",
        "dickhead*", "bastard*", "wanker*", "twat*", "bollocks", "piss", "pissed", "prick", "pricks", "cock",
        "cocks", "motherf*", "goddamn*", "slut*", "whore*", "wtf", "stfu", "fck*", "fk",
        // Dutch / Flemish
        "kut*", "klote*", "godverdomme", "godver", "tering*", "kanker*", "lul", "hoer*", "kloot*", "eikel*",
        // French
        "putain*", "merde*", "connard*", "connasse*", "salope*", "enculé*", "encule*", "bordel", "nique*", "pute*",
        // German
        "scheiße*", "scheisse*", "scheiss*", "arschloch*", "fotze*", "wichser*", "verdammt",
        // Spanish
        "mierda*", "puta*", "puto*", "joder", "coño", "cabrón*", "cabron*", "gilipollas", "pendejo*", "chingar*",
        // Italian
        "cazzo*", "stronzo*", "stronza*", "vaffanculo*", "minchia",
        // Portuguese
        "porra*", "caralho*", "foda*", "fodase", "merda*",
    ]

    /// The filler phrases as token lists, the longest first.
    var fillerPhrases: [[String]] {
        let list: [String]
        if let fillers {
            list = fillers
        } else {
            let code = language.isEmpty ? "en" : language.lowercased()
            let base = String(code.split(whereSeparator: { $0 == "-" || $0 == "_" }).first ?? "")
            list = CaptionCleanup.defaultFillers[code] ?? CaptionCleanup.defaultFillers[base] ?? []
        }
        return list.map(TranscriptSearch.tokens).filter { !$0.isEmpty }.sorted { $0.count > $1.count }
    }

    /// Whether a word, as said, is a swear word by the lists.
    public func isProfane(_ word: String) -> Bool {
        !ProfanityList(self).flaggedParts(in: word).isEmpty
    }

    /// Fold the dictionaries once per operation, even when a recording is
    /// reused in hundreds of cuts. Only wildcard entries need a linear scan.
    struct ProfanityList {
        private var exact: Set<String> = []
        private var prefixes: [String] = []
        private var substrings: [String] = []
        private var allowed: Set<String> = []
        private var phrases: [String: [[String]]] = [:]
        private var allowedPhrases: [String: [[String]]] = [:]
        private static let builtIn = ProfanityList(CaptionCleanup.defaultProfanity)

        private init(_ entries: [String]) {
            for entry in entries { add(entry) }
        }

        init(_ rules: CaptionCleanup) {
            self = Self.builtIn
            // A phrase is never also the concatenation of its words.
            for entry in rules.extraProfanity {
                let tokens = entry.contains(where: \.isWhitespace) ? TranscriptSearch.tokens(entry) : []
                if tokens.count > 1, let first = tokens.first {
                    phrases[first, default: []].append(tokens)
                } else {
                    add(entry)
                }
            }
            for entry in rules.allowedWords {
                let tokens = TranscriptSearch.tokens(entry)
                guard let first = tokens.first else { continue }
                if tokens.count > 1 { allowedPhrases[first, default: []].append(tokens) }
                else { allowed.insert(first) }
            }
        }

        private mutating func add(_ entry: String) {
            let e = entry.trimmingCharacters(in: .whitespaces).lowercased()
            let anywhere = e.hasPrefix("*") && e.hasSuffix("*") && e.count > 2
            let prefix = !anywhere && e.hasSuffix("*")
            let core = TranscriptSearch.token(e)
            guard !core.isEmpty else { return }
            if anywhere { substrings.append(core) }
            else if prefix { prefixes.append(core) }
            else { exact.insert(core) }
        }

        func matches(_ token: String) -> Bool {
            guard !token.isEmpty, !allowed.contains(token) else { return false }
            return exact.contains(token) || prefixes.contains(where: token.hasPrefix)
                || substrings.contains(where: { token.contains($0) })
        }

        /// A recognition segment can contain several words with one time
        /// range. A phrase match must never override an allowed word.
        func flaggedParts(in text: String) -> [Range<String.Index>] {
            let parts = TitleContent.wordRanges(in: text)
            guard parts.count > 1 else { return matches(TranscriptSearch.token(text)) ? parts : [] }
            let tokens = parts.map { TranscriptSearch.token(String(text[$0])) }
            // Ignore standalone punctuation when matching phrases, keeping
            // the original positions for caption timing. Mark all contiguous
            // occurrences, including overlapping ones, within this segment.
            let positions = tokens.indices.filter { !tokens[$0].isEmpty }
            let whole = positions.map { tokens[$0] }
            func spans(_ entries: [String: [[String]]]) -> Set<Int> {
                guard !entries.isEmpty else { return [] }
                var covered = Set<Int>()
                for i in whole.indices {
                    guard let candidates = entries[whole[i]] else { continue }
                    for candidate in candidates where whole[i...].starts(with: candidate) {
                        covered.formUnion(positions[i..<(i + candidate.count)])
                    }
                }
                return covered
            }
            let exempt = spans(allowedPhrases), phrase = spans(phrases)
            return positions.compactMap { i in
                let token = tokens[i]
                guard !exempt.contains(i), !allowed.contains(token), phrase.contains(i) || matches(token) else { return nil }
                return parts[i]
            }
        }
    }

    /// A swear word with its letters starred, punctuation kept: "Fuck!" → "F***!" (mask) or "****!" (hide).
    public func masked(_ word: String) -> String {
        guard profanity != .off else { return word }
        var out = ""
        var keptFirst = profanity == .hide
        for ch in word {
            if ch.isLetter || ch.isNumber {
                if keptFirst { out.append("*") } else { out.append(ch); keptFirst = true }
            } else {
                out.append(ch)
            }
        }
        return out
    }
}

/// How one speaker's captions look and sit (when the words have speakers: a transcript's labels, or assigned by
/// the user). Anything nil keeps the style's own.
public struct CaptionSpeakerStyle: Hashable, Codable, Sendable {
    /// Index into the transcript's speakers.
    public var speaker: Int
    public var color: RGBA?
    public var highlight: RGBA?
    /// Frame heights down from the centre (the clip's `transform.y`).
    public var verticalPosition: Double?
    /// Frame widths right of the centre (the clip's `transform.x`): e.g. −0.25 for someone on the left.
    public var horizontalPosition: Double?
    /// The outline round this speaker's letters (the title's `outline`); its extrusion is a darker shade of it.
    public var outline: RGBA?
    /// A glow round this speaker's letters (the title's `glow`).
    public var glow: RGBA?
    /// Where this speaker's head is over time (a tracked box, in sequence time), for captions that follow the
    /// speaker (`CaptionStyle.followSpeaker`).
    public var followPath: TrackedPath?

    public init(speaker: Int, color: RGBA? = nil, highlight: RGBA? = nil, verticalPosition: Double? = nil,
                horizontalPosition: Double? = nil, outline: RGBA? = nil, glow: RGBA? = nil, followPath: TrackedPath? = nil) {
        self.speaker = speaker; self.color = color; self.highlight = highlight
        self.verticalPosition = verticalPosition; self.horizontalPosition = horizontalPosition
        self.outline = outline; self.glow = glow; self.followPath = followPath
    }

    private enum CodingKeys: String, CodingKey {
        case speaker, color, highlight, verticalPosition, horizontalPosition, outline, glow, followPath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(speaker: try c.decodeIfPresent(Int.self, forKey: .speaker) ?? 0,
                  color: try c.decodeIfPresent(RGBA.self, forKey: .color),
                  highlight: try c.decodeIfPresent(RGBA.self, forKey: .highlight),
                  verticalPosition: try c.decodeIfPresent(Double.self, forKey: .verticalPosition),
                  horizontalPosition: try c.decodeIfPresent(Double.self, forKey: .horizontalPosition),
                  outline: try c.decodeIfPresent(RGBA.self, forKey: .outline),
                  glow: try c.decodeIfPresent(RGBA.self, forKey: .glow),
                  followPath: try c.decodeIfPresent(TrackedPath.self, forKey: .followPath))
    }

    /// The extrusion's colour for an outline: the same colour, darker.
    public static func extrusion(of outline: RGBA) -> RGBA {
        RGBA(outline.red * 0.55, outline.green * 0.55, outline.blue * 0.55, outline.alpha)
    }

    /// Colours easy to tell apart on video, for speakers in order (white first: the main voice stays plain).
    public static let palette: [RGBA] = [
        .white, RGBA(1, 0.86, 0.1), RGBA(0.35, 0.85, 1), RGBA(0.45, 1, 0.5), RGBA(1, 0.55, 0.8), RGBA(1, 0.6, 0.25),
    ]
}

extension CaptionStyle {
    /// The style with a colour from `CaptionSpeakerStyle.palette` for each of `count` speakers (keeping any
    /// speaker style already set).
    public func withSpeakerColors(count: Int) -> CaptionStyle {
        var out = self
        for speaker in 0..<max(0, min(count, 64)) where !out.speakerStyles.contains(where: { $0.speaker == speaker }) {
            let palette = CaptionSpeakerStyle.palette
            out.speakerStyles.append(CaptionSpeakerStyle(speaker: speaker, color: palette[speaker % palette.count]))
        }
        return out
    }

    /// The look and place of a caption said by `speaker`.
    public func look(for speaker: Int?) -> (title: TitleContent, x: Double?, y: Double) {
        var title = self.title
        var y = verticalPosition.isFinite ? verticalPosition : 0
        var x: Double?
        if let speaker, let s = speakerStyles.first(where: { $0.speaker == speaker }) {
            if let color = s.color { title.color = color }
            if let highlight = s.highlight { title.highlight = highlight }
            if let outline = s.outline {
                title.outline = outline
                // A title with an extrusion gets it in a darker shade of the speaker's outline.
                if title.extrude != nil { title.extrude = CaptionSpeakerStyle.extrusion(of: outline) }
            }
            if let glow = s.glow { title.glow = glow }
            if let v = s.verticalPosition, v.isFinite { y = v }
            if let h = s.horizontalPosition, h.isFinite { x = h }
        }
        return (title, x, y)
    }

    /// The limits actually used, after the mode.
    var rules: CaptionRules {
        var r = CaptionRules(perLine: max(1, maxCharactersPerLine), lines: min(max(1, maxLines), 2),
                             maxWords: maxWordsPerCaption > 0 ? maxWordsPerCaption : Int.max,
                             minDuration: max(.zero, minDuration), maxDuration: max(Time(seconds: 0.1), maxDuration),
                             gapToSplit: max(.zero, gapToSplit), closeGaps: max(.zero, closeGapsUnder),
                             keepTogether: keepNamesAndNumbersTogether)
        switch mode {
        case .lines: break
        case .shortPhrases:
            r.lines = 1
            if maxWordsPerCaption <= 0 { r.maxWords = 3 }
        case .singleWord:
            r.maxWords = 1
        }
        return r
    }
}

struct CaptionRules {
    var perLine: Int
    var lines: Int
    var maxWords: Int
    var minDuration: Time
    var maxDuration: Time
    var gapToSplit: Time
    var closeGaps: Time
    var keepTogether: Bool
}

extension Project {
    // MARK: Clean-up

    /// The words as captions show them: filler sounds left out (a sentence end they carried moves to the word
    /// before, and the next word gets the capital) and swear words masked. Timing is kept.
    public static func cleanedCaptionWords(_ words: [TranscribedWord], cleanup: CaptionCleanup) -> [TranscribedWord] {
        guard !cleanup.isOff else { return words }
        var out: [TranscribedWord] = []
        var capitaliseNext = false
        let phrases = cleanup.removeFillers ? cleanup.fillerPhrases : []
        let list = CaptionCleanup.ProfanityList(cleanup)
        let tokens = words.map { TranscriptSearch.token($0.text) }
        var i = 0
        while i < words.count {
            if let phrase = phrases.first(where: { p in
                i + p.count <= tokens.count && Array(tokens[i..<(i + p.count)]) == p
            }) {
                let dropped = words[i..<(i + phrase.count)]
                let lastText = dropped.last?.text ?? ""
                // "I went, uh." keeps its full stop on "went"; "Um, the game" starts with "The".
                if endsSentence(lastText), var before = out.last, !endsSentence(before.text) {
                    before.text = before.text.trimmingCharacters(in: CharacterSet(charactersIn: ",;:—"))
                        + String(lastText.reversed().prefix { !$0.isLetter && !$0.isNumber }.reversed())
                    out[out.count - 1] = before
                }
                if dropped.first?.text.first?.isUppercase == true, out.last.map({ endsSentence($0.text) }) ?? true {
                    capitaliseNext = true
                }
                i += phrase.count
                continue
            }
            var w = words[i]
            if cleanup.profanity != .off {
                let original = w.text
                for part in list.flaggedParts(in: original).reversed() {
                    w.text.replaceSubrange(part, with: cleanup.masked(String(original[part])))
                }
            }
            if capitaliseNext, let first = w.text.first, first.isLowercase {
                w.text = first.uppercased() + w.text.dropFirst()
            }
            capitaliseNext = false
            out.append(w)
            i += 1
        }
        return out
    }

    /// Where swear words are said (timeline stretches, not snapped), for bleeps: one per word, in time order.
    public static func profanityRanges(_ words: [TranscribedWord], cleanup: CaptionCleanup) -> [TimeRange] {
        let list = CaptionCleanup.ProfanityList(cleanup)
        return words.filter { !list.flaggedParts(in: $0.text).isEmpty }.map { TimeRange(start: $0.start, duration: $0.duration) }
            .sorted { $0.start < $1.start }
    }

    // MARK: Where a caption may break

    /// Words a number is said with ("20 kills", "5 million", "60 fps").
    static let unitWords: Set<String> = [
        "percent", "k", "m", "b", "million", "millions", "billion", "billions", "thousand", "thousands", "hundred",
        "hundreds", "fps", "hz", "ms", "kg", "km", "mph", "kph", "gb", "mb", "tb", "hp", "dollars", "dollar", "euros",
        "euro", "pounds", "kills", "kill", "deaths", "dmg", "damage", "points", "pts", "xp", "am", "pm", "seconds",
        "minutes", "hours", "years", "days", "times", "x", "procent", "miljoen", "duizend", "mille", "millions",
    ]

    /// Short words that read badly at the end of a line or caption ("the | game").
    static let leadingWords: Set<String> = [
        "a", "an", "the", "to", "of", "in", "on", "at", "for", "and", "or", "but", "my", "your", "his", "her", "our",
        "their", "its", "with", "from", "by", "de", "het", "een", "van", "le", "la", "les", "un", "une", "des", "du",
        "der", "die", "das", "ein", "eine", "el", "los", "las", "il", "lo", "gli", "o", "os", "as",
    ]

    /// How bad a break between two words is: 0 fine, about 1.5 to avoid (after "the"), 4 or more not inside a
    /// number or a name ("New | York", "20 | kills", "$ | 5"). `before` is the word before `a`.
    static func breakCost(_ a: String, _ b: String, before: String?) -> Double {
        let trailing = a.last.map { ".,;:!?…。，？！—)]\"'”’»".contains($0) } ?? false
        if trailing { return 0 }
        let ta = TranscriptSearch.token(a), tb = TranscriptSearch.token(b)
        let aDigit = a.last?.isNumber == true, bDigit = b.first?.isNumber == true
        if aDigit, bDigit || unitWords.contains(tb) || b.hasPrefix("%") { return 5 }
        if a.count <= 2, a.allSatisfy({ "$€£¥#@+-".contains($0) }) { return 5 }
        if bDigit, a.last?.isLetter == true { return 4 }               // "level 5", "GTA 6"
        if a.hasSuffix("-") || b.hasPrefix("-") { return 5 }
        let aCap = a.first?.isUppercase == true, bCap = b.first?.isUppercase == true
        let pronoun: Set<String> = ["i", "im", "ill", "ive", "id"]
        if aCap, bCap, !pronoun.contains(ta), !pronoun.contains(tb) {
            // A capital after a sentence's end is just its first word, not a name.
            if let before { return endsSentence(before) ? 1 : 4 }
            return 2
        }
        if leadingWords.contains(ta) { return 1.5 }
        return 0
    }

    /// The best place to end a caption in `group` when adding `next` would make it too much: the index of the
    /// first word to carry over (`group.count`: start the next caption with `next` alone). Prefers a full
    /// caption, punctuation, a pause, and never inside a number or a name; a short head is only taken where the
    /// break is clearly better.
    static func bestBreak(_ group: [TranscribedWord], next: TranscribedWord, rules r: CaptionRules,
                          before: TranscribedWord?) -> Int {
        let n = group.count
        guard n > 1 else { return n }
        let capacity = Double(r.perLine * r.lines)
        let all = group + [next]
        var best = n, bestScore = -Double.infinity
        for k in 1...n {
            let head = group[..<k]
            let headChars = Double(head.map(\.text.count).reduce(0, +) + k - 1)
            var fill = headChars / max(1, capacity)
            if r.maxWords < Int.max { fill = max(fill, Double(k) / Double(r.maxWords)) }
            let tail = Array(all[k...])
            // The carried words with `next` must make a caption of their own.
            if k < n {
                guard fill >= 0.5, tail.count <= r.maxWords,
                      wrap(tail.map(\.text), perLine: r.perLine).count <= r.lines,
                      tail[tail.count - 1].end - tail[0].start <= r.maxDuration else { continue }
            }
            let a = all[k - 1], b = all[k]
            var score = min(fill, 1) * 2
            if endsSentence(a.text) { score += 3 } else if endsClause(a.text) { score += 2 }
            let gap = b.start - a.end
            if r.gapToSplit > .zero, gap > .zero {
                score += min(Double(gap.flicks) / Double(r.gapToSplit.flicks), 1) * 1.5
            }
            if r.keepTogether {
                let prior = k >= 2 ? all[k - 2].text : before?.text
                score -= breakCost(a.text, b.text, before: prior)
            }
            if score >= bestScore { best = k; bestScore = score }
        }
        return best
    }
}
