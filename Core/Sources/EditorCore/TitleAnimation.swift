import Foundation

/// How a title (or caption) comes in.
public enum TextAnimationStyle: String, Codable, CaseIterable, Sendable {
    case none
    /// Fades in.
    case fade
    /// Grows from small with a little overshoot.
    case pop
    /// Grows gently from a bit smaller while fading in.
    case scaleUp
    /// Slides up into place while fading in.
    case slideUp
    /// Drops into place and bounces.
    case bounce
    /// Letters appear one by one: each word typed while it is said, or the whole text over the in-time when the
    /// words have no timing.
    case typewriter
    /// Each word pops in when it is said.
    case wordPop
    /// Every word shows; the word being said is highlighted and a little bigger, the ones said before stay
    /// highlighted.
    case karaoke
    /// Each word punches in from big when it is said, slightly tilted (each word its own way, the same every time);
    /// emphasised words shake. Loud gaming-video captions.
    case punch

    public var title: String {
        switch self {
        case .none: return "None"
        case .fade: return "Fade"
        case .pop: return "Pop"
        case .scaleUp: return "Scale up"
        case .slideUp: return "Slide up"
        case .bounce: return "Bounce"
        case .typewriter: return "Typewriter"
        case .wordPop: return "Word pop"
        case .karaoke: return "Karaoke"
        case .punch: return "Punch"
        }
    }

    /// Whether it moves word by word (following `TitleContent.words`) rather than the title as a whole.
    public var isPerWord: Bool { self == .typewriter || self == .wordPop || self == .karaoke || self == .punch }
}

/// How a title (or caption) goes out.
public enum TextOutStyle: String, Codable, CaseIterable, Sendable {
    case none, fade, pop, slideDown

    public var title: String {
        switch self {
        case .none: return "None"
        case .fade: return "Fade"
        case .pop: return "Pop"
        case .slideDown: return "Slide down"
        }
    }
}

/// How a title comes in and goes out. The in- and out-times are kept inside the clip (shared out when the clip is
/// too short for both).
public struct TitleAnimation: Hashable, Codable, Sendable {
    public var inStyle: TextAnimationStyle
    public var outStyle: TextOutStyle
    /// How long coming in takes; for word pop and karaoke, how long each word's pop takes (at most 0.4 s).
    public var inDuration: Time
    public var outDuration: Time

    public init(inStyle: TextAnimationStyle = .none, outStyle: TextOutStyle = .none,
                inDuration: Time = Time(seconds: 0.3), outDuration: Time = Time(seconds: 0.2)) {
        self.inStyle = inStyle; self.outStyle = outStyle; self.inDuration = inDuration; self.outDuration = outDuration
    }

    public static let none = TitleAnimation()

    public var isAnimated: Bool { inStyle != .none || outStyle != .none }

    func clamped() -> TitleAnimation {
        var a = self
        a.inDuration = inDuration.clamped(.zero, Time(seconds: 10))
        a.outDuration = outDuration.clamped(.zero, Time(seconds: 10))
        return a
    }
}

/// When one word of a title is said, for word-by-word styles. Matched to the title's words by their order.
public struct TitleWord: Hashable, Codable, Sendable {
    public var text: String
    /// When it starts, in the title clip's own time: time since the clip's start (for a clip cut off another title,
    /// since the original's start, like keyframes: `clip.sourceTime(at:)`).
    public var start: Time
    public var duration: Time
    /// Said with emphasis: drawn in `TitleContent.emphasisColor`, a little bigger (and shaken by `.punch`).
    public var emphasis: Bool

    public init(text: String, start: Time, duration: Time, emphasis: Bool = false) {
        self.text = text; self.start = start; self.duration = duration; self.emphasis = emphasis
    }

    private enum CodingKeys: String, CodingKey { case text, start, duration, emphasis }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = try c.decode(String.self, forKey: .text)
        start = try c.decode(Time.self, forKey: .start)
        duration = try c.decode(Time.self, forKey: .duration)
        emphasis = try c.decodeIfPresent(Bool.self, forKey: .emphasis) ?? false
    }

    public var end: Time { start + duration }
}

/// How one word is drawn in a frame.
public struct TitleWordState: Hashable, Sendable {
    public var opacity: Double
    /// Around the word's centre.
    public var scale: Double
    /// In letter sizes (the title's `size` times the frame's height), right and down.
    public var offsetX: Double
    public var offsetY: Double
    /// Degrees, clockwise, around the word's centre.
    public var rotation: Double
    /// Said with emphasis (see `TitleWord.emphasis`): drawn in `TitleContent.emphasisColor` when there is one.
    public var emphasis: Bool
    /// It is being said (or, in karaoke, was said): drawn in `highlight` (and over `highlightBackground` when it is
    /// the word being said; see `isCurrent`).
    public var highlighted: Bool
    /// It is the word being said.
    public var isCurrent: Bool
    /// How many of its characters show (typewriter); nil for all.
    public var visibleCharacters: Int?

    public init(opacity: Double = 1, scale: Double = 1, offsetX: Double = 0, offsetY: Double = 0, rotation: Double = 0,
                highlighted: Bool = false, isCurrent: Bool = false, emphasis: Bool = false,
                visibleCharacters: Int? = nil) {
        self.opacity = opacity; self.scale = scale; self.offsetX = offsetX; self.offsetY = offsetY
        self.rotation = rotation; self.highlighted = highlighted; self.isCurrent = isCurrent
        self.emphasis = emphasis; self.visibleCharacters = visibleCharacters
    }

    /// Drawn fully and in place (highlighting, emphasis and a word's resting tilt and size aside).
    public var isSettled: Bool { opacity == 1 && offsetX == 0 && offsetY == 0 && visibleCharacters == nil }
}

/// How a title is drawn at one moment: the whole title (opacity, scale around its centre, offset) and each word.
public struct TitleFrameState: Hashable, Sendable {
    public var opacity: Double
    public var scale: Double
    /// In letter sizes, right and down.
    public var offsetX: Double
    public var offsetY: Double
    /// One for each word of `TitleContent.wordRanges(in: displayText)`, in order.
    public var words: [TitleWordState]

    public init(opacity: Double = 1, scale: Double = 1, offsetX: Double = 0, offsetY: Double = 0,
                words: [TitleWordState] = []) {
        self.opacity = opacity; self.scale = scale; self.offsetX = offsetX; self.offsetY = offsetY; self.words = words
    }

    /// The whole title is in place, at full strength (its words may still move).
    public var isWholeAtRest: Bool { opacity == 1 && scale == 1 && offsetX == 0 && offsetY == 0 }
    /// Nothing moves: the whole title and every word are at rest (highlighting aside).
    public var isAtRest: Bool { isWholeAtRest && words.allSatisfy(\.isSettled) }
}

extension TitleContent {
    /// The words of a text, as drawn one by one: what lies between spaces and line breaks.
    public static func wordRanges(in text: String) -> [Range<String.Index>] {
        var out: [Range<String.Index>] = []
        var start: String.Index?
        var i = text.startIndex
        while i < text.endIndex {
            let blank = text[i].isWhitespace
            if blank, let s = start { out.append(s..<i); start = nil }
            if !blank, start == nil { start = i }
            i = text.index(after: i)
        }
        if let s = start { out.append(s..<text.endIndex) }
        return out
    }

    /// Whether a word, as typed, sounds emphasised: it ends with "!", or it is in capitals (two letters or more).
    public static func isEmphatic(_ word: String) -> Bool {
        let letters = word.filter(\.isLetter)
        if word.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’)]»")).hasSuffix("!") { return true }
        return letters.count >= 2 && letters == letters.uppercased() && letters != letters.lowercased()
    }

    /// Whether each drawn word is emphasised: from `words` when they match the text, else from how it is typed.
    func emphasis(count: Int) -> [Bool] {
        if words.count == count { return words.map(\.emphasis) }
        let ranges = TitleContent.wordRanges(in: text)
        guard ranges.count == count else { return Array(repeating: false, count: count) }
        return ranges.map { TitleContent.isEmphatic(String(text[$0])) }
    }

    /// Whether the title ever moves or changes as it plays.
    public var isAnimated: Bool {
        animation.isAnimated || highlight != nil || highlightBackground != nil
    }

    /// The timing of each drawn word, in the clip's own time: `words` when they match the text, else spread evenly
    /// over the clip (up to where it starts going out).
    func wordTimes(count: Int, clipDuration: Time, wordClockOffset: Time) -> [(start: Time, end: Time)] {
        guard count > 0 else { return [] }
        if words.count == count {
            return words.map { (start: $0.start - wordClockOffset, end: $0.end - wordClockOffset) }
        }
        let room = max(.zero, clipDuration - outLengths(clipDuration).out)
        return (0..<count).map { i in
            (start: Time(flicks: room.flicks * Int64(i) / Int64(count)),
             end: Time(flicks: room.flicks * Int64(i + 1) / Int64(count)))
        }
    }

    /// The in- and out-times, kept inside the clip: shared out in proportion when they don't both fit.
    func outLengths(_ clipDuration: Time) -> (in: Time, out: Time) {
        let length = max(.zero, clipDuration)
        var i = animation.inStyle == .none || animation.inStyle.isPerWord && animation.inStyle != .typewriter
            ? .zero : max(.zero, animation.inDuration)
        if animation.inStyle == .typewriter, words.count > 0 { i = .zero }
        var o = animation.outStyle == .none ? .zero : max(.zero, animation.outDuration)
        if i + o > length, i + o > .zero {
            let total = Double((i + o).flicks)
            i = Time(flicks: Int64(Double(length.flicks) * Double(i.flicks) / total))
            o = length - i
        }
        return (i, o)
    }

    /// How the title is drawn `time` after its clip starts, for a clip `clipDuration` long. `wordClockOffset` is
    /// where the clip starts in its own time (`clip.sourceStart`: not zero for a piece cut off another title), so
    /// word timing stays with the speech. All the movement of titles and captions is worked out here.
    public func layout(at time: Time, clipDuration: Time, wordClockOffset: Time = .zero) -> TitleFrameState {
        let text = displayText
        let ranges = TitleContent.wordRanges(in: text)
        let counts = ranges.map { text[$0].count }
        let times = wordTimes(count: ranges.count, clipDuration: clipDuration, wordClockOffset: wordClockOffset)
        let lengths = outLengths(clipDuration)
        var state = TitleFrameState(words: Array(repeating: TitleWordState(), count: ranges.count))
        let style = animation.inStyle

        // The word being said: from its start until the next one starts (the last one until the clip ends).
        var current: Int?
        for (i, w) in times.enumerated() where time >= w.start {
            let next = i + 1 < times.count ? times[i + 1].start : Time(flicks: Int64.max / 4)
            if time < max(next, w.start + Time(flicks: 1)) { current = i }
        }
        let emphasised = emphasis(count: ranges.count)
        for i in state.words.indices {
            state.words[i].isCurrent = i == current
            state.words[i].highlighted = i == current
            state.words[i].emphasis = emphasised[i]
            // Emphasised words stand out a little when there is a colour for them.
            if emphasised[i], emphasisColor != nil { state.words[i].scale = 1.15 }
        }

        // The whole title coming in.
        if lengths.in > .zero, time < lengths.in, !style.isPerWord || style == .typewriter {
            let p = Ease.progress(time, over: lengths.in)
            switch style {
            case .none, .wordPop, .karaoke, .punch: break
            case .fade:
                state.opacity = Ease.inOut(p)
            case .pop:
                state.opacity = min(1, p * 3)
                state.scale = 0.5 + 0.5 * Ease.outBack(p)
            case .scaleUp:
                state.opacity = Ease.inOut(p)
                state.scale = 0.8 + 0.2 * Ease.inOut(p)
            case .slideUp:
                state.opacity = Ease.inOut(p)
                state.offsetY = 1.2 * (1 - Ease.inOut(p))
            case .bounce:
                state.opacity = min(1, p * 4)
                state.offsetY = -1.5 * (1 - Ease.outBounce(p))
            case .typewriter:
                // Without word timing: every character over the in-time, in order.
                let total = counts.reduce(0, +)
                var shown = Int((Double(total) * p).rounded(.down))
                for i in state.words.indices {
                    let n = min(counts[i], shown)
                    shown -= n
                    state.words[i].visibleCharacters = n
                    if n == 0 { state.words[i].opacity = 0 }
                }
            }
        }
        if style == .typewriter, words.count == ranges.count, !ranges.isEmpty {
            for i in state.words.indices {
                let w = times[i]
                if time >= w.end { continue }
                let p = w.end > w.start ? Ease.progress(time - w.start, over: w.end - w.start) : (time >= w.start ? 1 : 0)
                let n = Int((Double(counts[i]) * p).rounded(.down))
                if n >= counts[i] { continue }
                state.words[i].visibleCharacters = n
                if n == 0 { state.words[i].opacity = 0 }
            }
        }

        // Word by word.
        let pop = min(max(.zero, animation.inDuration), Time(seconds: 0.4))
        if style == .wordPop {
            for i in state.words.indices {
                let w = times[i]
                let rest = state.words[i].scale
                if time < w.start {
                    state.words[i].opacity = 0
                    state.words[i].scale = rest * 0.5
                    state.words[i].offsetY = 0.25
                } else if pop > .zero, time < w.start + pop {
                    let p = Ease.progress(time - w.start, over: pop)
                    state.words[i].opacity = min(1, p * 2.5)
                    state.words[i].scale = rest * (0.5 + 0.5 * Ease.outBack(p))
                    state.words[i].offsetY = 0.25 * (1 - Ease.inOut(p))
                }
            }
        }
        if style == .punch {
            for i in state.words.indices {
                let w = times[i]
                let rest = state.words[i].scale
                // A slight tilt of its own, the same every time: from the word's place in the title.
                state.words[i].rotation = Ease.tilt(i) * 5
                if time < w.start {
                    state.words[i].opacity = 0
                    continue
                }
                let elapsed = time - w.start
                if pop > .zero, elapsed < pop {
                    let p = Ease.progress(elapsed, over: pop)
                    state.words[i].opacity = min(1, p * 4)
                    state.words[i].scale = rest * (1.8 - 0.8 * Ease.outBack(p))
                } else if emphasised[i] {
                    // A quick shake once it has landed, dying away.
                    let shake = Time(seconds: 0.3)
                    let after = elapsed - pop
                    if after < shake {
                        let p = Ease.progress(after, over: shake)
                        state.words[i].offsetX = 0.08 * sin(p * .pi * 8) * (1 - p)
                        state.words[i].rotation += 4 * sin(p * .pi * 6) * (1 - p)
                    }
                }
            }
        }
        if style == .karaoke {
            for i in state.words.indices {
                let w = times[i]
                state.words[i].highlighted = time >= w.start
                guard i == current else { continue }
                // The word being said grows a little, quickly, then stays so until the next one.
                let grow = pop > .zero ? Ease.outBack(Ease.progress(time - w.start, over: pop)) : 1
                state.words[i].scale *= 1 + 0.12 * grow
            }
        }

        // The whole title going out.
        if lengths.out > .zero, time > clipDuration - lengths.out {
            let p = Ease.progress(time - (clipDuration - lengths.out), over: lengths.out)
            switch animation.outStyle {
            case .none: break
            case .fade:
                state.opacity *= 1 - Ease.inOut(p)
            case .pop:
                state.opacity *= 1 - Ease.inOut(p)
                state.scale *= max(0, 1 - Ease.inBack(p) * 0.6)
            case .slideDown:
                state.opacity *= 1 - Ease.inOut(p)
                state.offsetY += 1.2 * Ease.inOut(p)
            }
        }
        return state
    }
}

extension Clip {
    /// How a title clip is drawn at a timeline time; nil for other clips.
    public func titleLayout(at time: Time) -> TitleFrameState? {
        title?.layout(at: time - start, clipDuration: duration, wordClockOffset: sourceStart)
    }
}

/// Easing curves for titles, each from 0 at 0 to 1 at 1.
enum Ease {
    /// How far along a stretch of `length` a time `elapsed` into it is, 0…1.
    static func progress(_ elapsed: Time, over length: Time) -> Double {
        guard length > .zero else { return elapsed >= .zero ? 1 : 0 }
        return min(max(Double(elapsed.flicks) / Double(length.flicks), 0), 1)
    }

    /// Slow, quicker, slow.
    static func inOut(_ t: Double) -> Double {
        t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
    }

    /// Past the end a little, then back: a pop.
    static func outBack(_ t: Double) -> Double {
        let c1 = 1.70158, c3 = c1 + 1
        return 1 + c3 * pow(t - 1, 3) + c1 * pow(t - 1, 2)
    }

    /// Back a little first, then away.
    static func inBack(_ t: Double) -> Double {
        let c1 = 1.70158, c3 = c1 + 1
        return c3 * t * t * t - c1 * t * t
    }

    /// −1…1, the same for the same number every time (a fixed scramble of it).
    static func tilt(_ index: Int) -> Double {
        var x = UInt64(truncatingIfNeeded: index &+ 1) &* 0x9E37_79B9_7F4A_7C15
        x ^= x >> 31
        x = x &* 0xBF58_476D_1CE4_E5B9
        x ^= x >> 29
        return Double(x % 2001) / 1000 - 1
    }

    /// Lands and bounces twice.
    static func outBounce(_ t: Double) -> Double {
        let n1 = 7.5625, d1 = 2.75
        if t < 1 / d1 { return n1 * t * t }
        if t < 2 / d1 { let u = t - 1.5 / d1; return n1 * u * u + 0.75 }
        if t < 2.5 / d1 { let u = t - 2.25 / d1; return n1 * u * u + 0.9375 }
        let u = t - 2.625 / d1
        return n1 * u * u + 0.984375
    }
}
