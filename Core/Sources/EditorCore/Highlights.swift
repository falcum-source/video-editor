import Foundation

// "Find highlights" for long gameplay recordings, worked out on the device (no cloud): every second of a media file
// gets a score from several cues, and the best stretches become highlights, put on the timeline as markers, as
// subclips in a "Highlights" bin, or assembled in order in a new sequence.
//
// The cues (`HighlightCue`), each read per second of the file's own time:
// - action: sudden rises in loudness (gunfire, explosions, hits): the strongest rise in the second over the 200 ms
//   before it, and how many such rises come in a few seconds (a burst of fire).
// - intensity: how loud it is over about five seconds, against the recording's usual level.
// - voice: the player getting excited: their voice louder and higher than their own usual voice (shouting,
//   laughing). Read from a microphone stream of its own when the file has several sound streams, else from the
//   sound itself.
// - keywords: excited words in the transcript, when there is one ("let's go", "oh my god", "clutch", "ace", in
//   several languages; `HighlightKeywords`).
// - motion: how much the picture changes (colour histograms of small frames, as scene detection reads them).
// - region: new detail appearing in a chosen part of the picture (the kill feed corner): `HighlightRegion`.
//
// The engine reads the file in the background (sound streamed in blocks, frames a few a second) and fills a
// `HighlightSignals` with `HighlightAudioAnalyzer` and `HighlightVideoAccumulator`; everything after that is here
// and instant: `HighlightScorer` turns the signals into a 0…1 score per second (each cue scaled against the
// recording itself, then weighted), `HighlightFinder` picks the peaks, merges near ones, pads them and keeps their
// lengths in bounds. Moving a slider (weights, threshold, count, padding) needs no new reading.

/// One kind of evidence that a moment is a highlight.
public enum HighlightCue: String, Codable, CaseIterable, Sendable {
    case action, intensity, voice, keywords, motion, region

    public var title: String {
        switch self {
        case .action: return "Action"
        case .intensity: return "Intensity"
        case .voice: return "Voice"
        case .keywords: return "Words"
        case .motion: return "Motion"
        case .region: return "On screen"
        }
    }
}

// MARK: - Keywords

/// An excited word or phrase heard in a transcript, in the file's own time.
public struct HighlightKeywordHit: Hashable, Codable, Sendable {
    public var time: Time
    public var duration: Time
    /// The phrase as listed (or the stretched word as heard, for "yesss").
    public var phrase: String
    public var weight: Double

    public init(time: Time, duration: Time, phrase: String, weight: Double) {
        self.time = time; self.duration = duration; self.phrase = phrase; self.weight = weight
    }
}

/// The excited words and phrases looked for in transcripts, each with a weight (1: a sure sign, 0.5: a hint).
/// Matching ignores case, accents, punctuation and apostrophes ("Let's GO!" is "lets go"), and letters held long
/// ("gooooo" is "go"). A word with a letter held three times or more is a hint of its own.
public struct HighlightKeywords: Hashable, Codable, Sendable {
    public var phrases: [String: Double]
    /// Weight of a word with a letter held long ("yesss", "noooo"); 0 to ignore them.
    public var stretchedWordWeight: Double

    public init(phrases: [String: Double], stretchedWordWeight: Double = 0.5) {
        self.phrases = phrases; self.stretchedWordWeight = stretchedWordWeight
    }

    /// English, Dutch, French, German, Spanish, Portuguese and Italian gaming exclamations.
    public static let standard = HighlightKeywords(phrases: {
        var p: [String: Double] = [:]
        let strong = [
            // English
            "lets go", "oh my god", "oh my gosh", "omg", "clutch", "ace", "no way", "holy", "insane",
            "headshot", "one tap", "one tapped", "triple kill", "quad kill", "double kill", "multi kill", "team wipe",
            "wiped", "get in", "what a shot", "are you kidding", "you kidding me", "oh no", "hell yeah",
            "huge", "massive", "sheesh", "noscope", "no scope", "flick",
            // Dutch / Flemish
            "kom op", "oh mijn god", "allee", "allez", "ongelooflijk", "zalig", "wat een schot", "nee toch",
            "amai", "wauw",
            // French
            "oh mon dieu", "incroyable", "cest fou", "trop fort", "cest pas possible", "quel tir", "mais non",
            // German
            "los gehts", "oh mein gott", "wahnsinn", "krass", "alter", "unglaublich", "was fur ein schuss",
            // Spanish
            "vamos", "dios mio", "increible", "que locura", "no puede ser", "madre mia",
            // Portuguese
            "vamo", "vamoo", "meu deus", "caramba", "que isso", "nao acredito",
            // Italian
            "andiamo", "dio mio", "pazzesco", "incredibile",
        ]
        let hints = [
            "yes", "wow", "nice", "what", "gg", "ez", "easy", "dude", "bro", "lol", "haha", "hahaha", "oh", "go",
            "ja", "jaa", "oui", "si", "sim", "boom", "pog", "poggers", "crazy", "sick", "clean", "unreal",
        ]
        for s in strong { p[s] = 1 }
        for h in hints { p[h] = 0.4 }
        return p
    }())

    /// A text as matching sees it: lower case, no accents or apostrophes, letters held long cut to one, words split
    /// at anything that isn't a letter or digit.
    public static func tokens(_ text: String) -> [String] {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en"))
            .lowercased()
            .replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "")
        var out: [String] = [], word = ""
        for ch in folded {
            if ch.isLetter || ch.isNumber { word.append(ch) } else if !word.isEmpty { out.append(word); word = "" }
        }
        if !word.isEmpty { out.append(word) }
        return out.map(unstretched)
    }

    /// Runs of three or more of the same letter cut to one ("gooo" → "go"; "good" stays).
    static func unstretched(_ word: String) -> String {
        let chars = Array(word)
        var out = "", i = 0
        while i < chars.count {
            var j = i
            while j < chars.count, chars[j] == chars[i] { j += 1 }
            out += j - i >= 3 ? String(chars[i]) : String(chars[i..<j])
            i = j
        }
        return out
    }

    static func isStretched(_ word: String) -> Bool {
        let chars = Array(word.lowercased())
        guard chars.count >= 3 else { return false }
        for i in 2..<chars.count where chars[i].isLetter && chars[i] == chars[i - 1] && chars[i] == chars[i - 2] { return true }
        return false
    }

    /// Every phrase heard in a transcript's words (in time order). Longer phrases win over the words inside them
    /// ("oh my god" is one hit, not also "oh").
    public func hits(in words: [TranscriptWord]) -> [HighlightKeywordHit] {
        // Each transcript word may hold several tokens ("let's go!" as one word); each token keeps its word's time.
        var tokens: [(text: String, word: Int)] = []
        for (w, word) in words.enumerated() { for t in HighlightKeywords.tokens(word.text) { tokens.append((t, w)) } }
        var table: [[String]: (phrase: String, weight: Double)] = [:]
        var longest = 1
        for (phrase, weight) in phrases where weight > 0 {
            let key = HighlightKeywords.tokens(phrase)
            guard !key.isEmpty else { continue }
            // Two phrases the same once matched ("lets go", "let's go"): the heavier, then the first by name.
            if let known = table[key], known.weight > weight || (known.weight == weight && known.phrase < phrase) { continue }
            table[key] = (phrase, weight)
            longest = max(longest, key.count)
        }
        var out: [HighlightKeywordHit] = []
        var i = 0
        while i < tokens.count {
            var matched = 0
            for n in stride(from: min(longest, tokens.count - i), through: 1, by: -1) {
                let key = tokens[i..<(i + n)].map(\.text)
                guard let found = table[key] else { continue }
                let first = words[tokens[i].word], last = words[tokens[i + n - 1].word]
                out.append(HighlightKeywordHit(time: first.start, duration: max(.zero, last.end - first.start),
                                               phrase: found.phrase, weight: found.weight))
                matched = n
                break
            }
            if matched == 0 {
                let word = words[tokens[i].word]
                if stretchedWordWeight > 0, HighlightKeywords.isStretched(word.text),
                   out.last.map({ $0.time != word.start }) ?? true {
                    out.append(HighlightKeywordHit(time: word.start, duration: word.duration,
                                                   phrase: word.text.trimmingCharacters(in: .punctuationCharacters),
                                                   weight: stretchedWordWeight))
                }
                matched = 1
            }
            i += matched
        }
        return out
    }
}

// MARK: - Reading the sound

/// What `HighlightAudioAnalyzer` found, one value per second of the sound.
public struct HighlightAudioFeatures: Hashable, Codable, Sendable {
    /// Mean level in the second, dBFS (−100 for silence).
    public var loudness: [Float]
    /// The strongest sudden rise in the second: dB above the quieter part of the 200 ms before it (0: none).
    public var transients: [Float]
    /// How many sudden rises of `HighlightAudioAnalyzer.burstRise` or more start in the second.
    public var bursts: [Float]
    /// The voice's pitch in the second (median of its voiced moments), Hz; 0 when nothing voiced. Empty when the
    /// analyzer didn't track pitch.
    public var pitch: [Float]
    /// The share of the second that is voiced (0…1). Empty when the analyzer didn't track pitch.
    public var voiced: [Float]

    public init(loudness: [Float] = [], transients: [Float] = [], bursts: [Float] = [], pitch: [Float] = [],
                voiced: [Float] = []) {
        self.loudness = loudness; self.transients = transients; self.bursts = bursts; self.pitch = pitch
        self.voiced = voiced
    }

    public var seconds: Int { loudness.count }
}

/// Reads one sound stream for highlights, a buffer at a time, so a recording hours long is never held whole. Blocks
/// of 25 ms: their level, how far it rises over the 200 ms before (a shot, a hit), and with `tracksPitch` the
/// voice's pitch (normalised autocorrelation on the sound halved in rate, 75–500 Hz). Plain Swift, no state shared.
public struct HighlightAudioAnalyzer: Sendable {
    public static let blockSeconds = 0.025
    /// A rise of this many dB over the 200 ms before counts as a shot in `bursts`.
    public static let burstRise: Float = 9
    /// Blocks quieter than this (dBFS) are neither a shot nor a voice.
    public static let floor: Float = -50

    public let sampleRate: Double
    public let tracksPitch: Bool
    private let block: Int
    private let decimation: Int
    private var pending: [Float] = []
    private var lastBlock: [Float] = []
    private var history: [Float] = []        // the last 8 blocks' power
    private var blockIndex = 0
    private var rising = false
    // The second being filled.
    private var second = 0
    private var power: Double = 0, blocks = 0, maxRise: Float = 0, rises = 0, voicedBlocks = 0
    private var pitches: [Float] = []
    private var out = HighlightAudioFeatures()

    public init(sampleRate: Double, tracksPitch: Bool) {
        self.sampleRate = sampleRate > 0 ? sampleRate : AnalysisSignal.standardRate
        self.tracksPitch = tracksPitch
        block = max(8, Int((self.sampleRate * HighlightAudioAnalyzer.blockSeconds).rounded()))
        decimation = max(1, Int(self.sampleRate / 5_000))
    }

    /// Adds the next samples (one channel, −1…1).
    public mutating func add(_ samples: [Float]) {
        samples.withUnsafeBufferPointer { add($0) }
    }

    public mutating func add(_ samples: UnsafeBufferPointer<Float>) {
        var i = 0
        while i < samples.count {
            let take = min(block - pending.count, samples.count - i)
            pending.append(contentsOf: samples[i..<(i + take)])
            i += take
            if pending.count == block { process(); pending.removeAll(keepingCapacity: true) }
        }
    }

    /// The features of everything added (a last part-block counts as a block).
    public func finish() -> HighlightAudioFeatures {
        var copy = self
        if !copy.pending.isEmpty { copy.process() }
        if copy.blocks > 0 { copy.closeSecond() }
        if !copy.tracksPitch { copy.out.pitch = []; copy.out.voiced = [] }
        return copy.out
    }

    private mutating func process() {
        let x = pending
        let start = blockIndex * block
        blockIndex += 1
        let s = Int(Double(start) / sampleRate)
        while s > second { closeSecond(); second += 1 }

        var sum: Double = 0
        for v in x { sum += Double(v) * Double(v) }
        let p = sum / Double(max(1, x.count))
        let db = Float(10 * log10(p + 1e-10))
        var rise: Float = 0
        if history.count == 8 {
            // Not before 200 ms have been heard (a recording that starts loud doesn't start with a shot). Against
            // the quieter part of the 200 ms before (its lower quartile), so each shot of a burst counts, not only
            // the first.
            let quiet = history.sorted()[history.count / 4]
            rise = max(0, db - Float(10 * log10(Double(quiet) + 1e-10)))
        }
        if db < HighlightAudioAnalyzer.floor { rise = 0 }
        history.append(Float(p))
        if history.count > 8 { history.removeFirst() }
        power += p
        blocks += 1
        maxRise = max(maxRise, rise)
        let isRising = rise >= HighlightAudioAnalyzer.burstRise
        if isRising && !rising { rises += 1 }
        rising = isRising

        if tracksPitch, db >= HighlightAudioAnalyzer.floor, !lastBlock.isEmpty,
           let f0 = HighlightAudioAnalyzer.pitch(lastBlock + x, sampleRate: sampleRate, decimation: decimation) {
            pitches.append(f0)
            voicedBlocks += 1
        }
        lastBlock = x
    }

    /// Appends the second being filled (an empty one when no block fell in it).
    private mutating func closeSecond() {
        if blocks == 0 { appendEmpty(); return }
        out.loudness.append(Float(10 * log10(power / Double(blocks) + 1e-10)).clampedLevel)
        out.transients.append(maxRise)
        out.bursts.append(Float(rises))
        let sorted = pitches.sorted()
        out.pitch.append(sorted.isEmpty ? 0 : sorted[sorted.count / 2])
        out.voiced.append(Float(voicedBlocks) / Float(blocks))
        power = 0; blocks = 0; maxRise = 0; rises = 0; voicedBlocks = 0
        pitches.removeAll(keepingCapacity: true)
    }

    private mutating func appendEmpty() {
        out.loudness.append(-100); out.transients.append(0); out.bursts.append(0); out.pitch.append(0); out.voiced.append(0)
    }

    /// The pitch of a short stretch of voice (Hz), nil when it isn't voiced: the normalised square difference
    /// (McLeod) on the sound averaged down by `decimation`, its first peak within 85 % of the highest.
    static func pitch(_ x: [Float], sampleRate: Double, decimation: Int) -> Float? {
        let d = max(1, decimation)
        let n = x.count / d
        guard n >= 32 else { return nil }
        var y = [Float](repeating: 0, count: n)
        for i in 0..<n {
            var s: Float = 0
            for k in 0..<d { s += x[i * d + k] }
            y[i] = s / Float(d)
        }
        let rate = sampleRate / Double(d)
        let minLag = max(2, Int(rate / 500)), maxLag = min(n / 2, Int((rate / 75).rounded(.up)))
        guard maxLag > minLag + 2 else { return nil }
        var nsdf = [Float](repeating: 0, count: maxLag + 2)
        y.withUnsafeBufferPointer { v in
            for lag in minLag...(maxLag + 1) {
                var r: Float = 0, e: Float = 0
                for i in 0..<(n - lag) {
                    let a = v[i], b = v[i + lag]
                    r += a * b
                    e += a * a + b * b
                }
                nsdf[lag] = e > 1e-9 ? 2 * r / e : 0
            }
        }
        var best: Float = 0
        for lag in minLag...maxLag { best = max(best, nsdf[lag]) }
        guard best >= 0.6 else { return nil }
        for lag in (minLag + 1)...maxLag where nsdf[lag] >= 0.85 * best && nsdf[lag] >= nsdf[lag - 1] && nsdf[lag] >= nsdf[lag + 1] {
            // Parabolic interpolation around the peak.
            let a = nsdf[lag - 1], b = nsdf[lag], c = nsdf[lag + 1]
            let den = a - 2 * b + c
            let shift = abs(den) > 1e-9 ? 0.5 * (a - c) / den : 0
            let period = Double(lag) + Double(max(-0.5, min(0.5, shift)))
            return Float(rate / period)
        }
        return nil
    }
}

private extension Float {
    var clampedLevel: Float { isFinite ? Swift.min(Swift.max(self, -100), 0) : -100 }
}

// MARK: - Reading the picture

/// A part of the picture to watch (the kill feed, a score), as fractions of the upright picture, from its top
/// left. `topRightFeed` suits most shooters' kill feed.
public struct HighlightRegion: Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    public static let topRightFeed = HighlightRegion(x: 0.68, y: 0.02, width: 0.30, height: 0.22)
    public static let topLeftFeed = HighlightRegion(x: 0.02, y: 0.02, width: 0.30, height: 0.22)

    /// Inside the picture, at least 2 % each way.
    public var clamped: HighlightRegion {
        func ok(_ v: Double, _ fallback: Double) -> Double { v.isFinite ? v : fallback }
        let x0 = min(max(ok(x, 0), 0), 0.98), y0 = min(max(ok(y, 0), 0), 0.98)
        let w = min(max(ok(width, 1), 0.02), 1 - x0), h = min(max(ok(height, 1), 0.02), 1 - y0)
        return HighlightRegion(x: x0, y: y0, width: w, height: h)
    }

    /// The pixels it covers in a picture of that size (at least one each way).
    public func pixelBounds(width w: Int, height h: Int) -> (x: Range<Int>, y: Range<Int>) {
        let r = clamped
        let x0 = min(max(0, Int((r.x * Double(w)).rounded(.down))), max(0, w - 1))
        let y0 = min(max(0, Int((r.y * Double(h)).rounded(.down))), max(0, h - 1))
        let x1 = min(w, max(x0 + 1, Int(((r.x + r.width) * Double(w)).rounded(.up))))
        let y1 = min(h, max(y0 + 1, Int(((r.y + r.height) * Double(h)).rounded(.up))))
        return (x0..<x1, y0..<y1)
    }

    /// How much fine detail (text, icons) a grey picture of the region holds: the mean step between neighbouring
    /// pixels across, 0…1.
    public static func detail(_ luma: [UInt8], width: Int) -> Float {
        guard width > 1, luma.count >= width else { return 0 }
        let rows = luma.count / width
        var sum = 0
        for r in 0..<rows {
            let base = r * width
            for c in 1..<width { sum += abs(Int(luma[base + c]) - Int(luma[base + c - 1])) }
        }
        return Float(sum) / Float(rows * (width - 1)) / 255
    }

    /// The mean change between two grey pictures of the region, 0…1 (0 when their sizes differ).
    public static func difference(_ a: [UInt8], _ b: [UInt8]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var sum = 0
        for i in a.indices { sum += abs(Int(a[i]) - Int(b[i])) }
        return Float(sum) / Float(a.count) / 255
    }
}

/// What `HighlightVideoAccumulator` found, one value per second of the picture.
public struct HighlightVideoFeatures: Hashable, Codable, Sendable {
    /// Mean change between the frames read in the second (colour histogram distance, 0…1).
    public var motion: [Float]
    /// The most new detail that appeared in the region in the second (0…1); empty without a region.
    public var region: [Float]

    public init(motion: [Float] = [], region: [Float] = []) { self.motion = motion; self.region = region }

    /// The motion of a file already read for scene detection (`SceneSignal.difference`, per frame), per second, so
    /// it needs no reading of its own. Seconds it doesn't cover are 0.
    public init(scenes: SceneSignal, seconds: Int) {
        var sum = [Double](repeating: 0, count: max(0, seconds)), count = [Int](repeating: 0, count: max(0, seconds))
        for (i, t) in scenes.times.enumerated() where i > 0 && i < scenes.difference.count {
            let s = Int(t.seconds)
            guard s >= 0, s < sum.count else { continue }
            sum[s] += Double(scenes.difference[i]); count[s] += 1
        }
        self.init(motion: sum.indices.map { count[$0] > 0 ? Float(sum[$0] / Double(count[$0])) : 0 })
    }
}

/// Turns frames read in time order (a few a second is enough) into per-second motion and region change. Give each
/// frame's colour histogram (as scene detection makes it) and, when a region is watched, its grey pixels.
public struct HighlightVideoAccumulator: Sendable {
    private var previous: [Float]?
    private var previousRegion: [UInt8]?
    private var previousDetail: Float = 0
    private var motionSum: [Double] = [], motionCount: [Int] = []
    private var regionMax: [Float] = []
    private var watchesRegion = false

    public init() {}

    public mutating func add(time: Time, histogram: [Float], region: [UInt8]? = nil, regionWidth: Int = 0) {
        let s = max(0, Int(time.seconds))
        while motionSum.count <= s { motionSum.append(0); motionCount.append(0); regionMax.append(0) }
        let h = SceneSignal.normalized(histogram)
        if let previous, !h.isEmpty {
            motionSum[s] += Double(SceneSignal.distance(previous, h))
            motionCount[s] += 1
        }
        if !h.isEmpty { previous = h }
        if let region, regionWidth > 0, !region.isEmpty {
            watchesRegion = true
            let detail = HighlightRegion.detail(region, width: regionWidth)
            if let before = previousRegion {
                // New detail appearing (an entry added) counts fully; any change (it moved, it went) half.
                let value = max(max(0, detail - previousDetail) * 4, HighlightRegion.difference(before, region) * 0.5)
                regionMax[s] = max(regionMax[s], min(1, value))
            }
            previousRegion = region
            previousDetail = detail
        }
    }

    public func finish(seconds: Int? = nil) -> HighlightVideoFeatures {
        let n = seconds ?? motionSum.count
        var motion = [Float](repeating: 0, count: n), region = [Float](repeating: 0, count: n)
        for s in 0..<min(n, motionSum.count) {
            motion[s] = motionCount[s] > 0 ? Float(motionSum[s] / Double(motionCount[s])) : 0
            region[s] = regionMax[s]
        }
        return HighlightVideoFeatures(motion: motion, region: watchesRegion ? region : [])
    }
}

// MARK: - The signals of one recording

/// Everything read from one media file for highlights, per second of its own time. Saved by the engine beside the
/// project (`highlights-<media id>.json`) so new settings need no new reading.
public struct HighlightSignals: Hashable, Codable, Sendable {
    public static let currentFormat = 1

    public var format: Int
    public var mediaID: UUID
    public var duration: Time
    /// The main sound (the game, or everything), when read.
    public var audio: HighlightAudioFeatures?
    /// The voice (a microphone stream, or the main sound when the file has only one), when read.
    public var voice: HighlightAudioFeatures?
    /// Which sound stream `voice` came from (0 = the first), nil when it is the main sound.
    public var voiceStream: Int?
    public var video: HighlightVideoFeatures?
    /// The region `video.region` watched.
    public var region: HighlightRegion?

    public init(mediaID: UUID, duration: Time, audio: HighlightAudioFeatures? = nil, voice: HighlightAudioFeatures? = nil,
                voiceStream: Int? = nil, video: HighlightVideoFeatures? = nil, region: HighlightRegion? = nil) {
        format = HighlightSignals.currentFormat
        self.mediaID = mediaID; self.duration = duration; self.audio = audio; self.voice = voice
        self.voiceStream = voiceStream; self.video = video; self.region = region
    }

    /// Whole seconds covered (a last part-second counts).
    public var seconds: Int { max(0, Int(duration.seconds.rounded(.up))) }
}

// MARK: - Scoring

/// How much each cue counts (0 leaves it out).
public struct HighlightWeights: Hashable, Codable, Sendable {
    public var action: Double = 1
    public var intensity: Double = 0.6
    public var voice: Double = 1
    public var keywords: Double = 1.2
    public var motion: Double = 0.4
    public var region: Double = 1

    public init(action: Double = 1, intensity: Double = 0.6, voice: Double = 1, keywords: Double = 1.2,
                motion: Double = 0.4, region: Double = 1) {
        self.action = action; self.intensity = intensity; self.voice = voice; self.keywords = keywords
        self.motion = motion; self.region = region
    }

    public static let standard = HighlightWeights()

    public subscript(cue: HighlightCue) -> Double {
        get {
            let w: Double
            switch cue {
            case .action: w = action
            case .intensity: w = intensity
            case .voice: w = voice
            case .keywords: w = keywords
            case .motion: w = motion
            case .region: w = region
            }
            return w.isFinite ? min(max(w, 0), 10) : 0
        }
        set {
            switch cue {
            case .action: action = newValue
            case .intensity: intensity = newValue
            case .voice: voice = newValue
            case .keywords: keywords = newValue
            case .motion: motion = newValue
            case .region: region = newValue
            }
        }
    }
}

/// A recording's score per second, with each cue's own part (each 0…1).
public struct HighlightScores: Hashable, Sendable {
    /// The combined score, 0…1, per second.
    public var seconds: [Double]
    /// Each cue that was read, scaled 0…1 against the recording, per second.
    public var parts: [HighlightCue: [Double]]
    public var keywordHits: [HighlightKeywordHit]

    public init(seconds: [Double], parts: [HighlightCue: [Double]], keywordHits: [HighlightKeywordHit] = []) {
        self.seconds = seconds; self.parts = parts; self.keywordHits = keywordHits
    }
}

public enum HighlightScorer {
    /// How much of the score is the strongest single cue (the rest is the weighted mean of all of them): a
    /// moment shown by one cue alone (only the kill feed, only a shout) still scores, and moments where several
    /// agree score higher.
    public static let strongestShare = 0.5

    /// Scores every second. `keywordHits` from `HighlightKeywords.hits(in:)` on the file's transcript.
    public static func score(_ signals: HighlightSignals, keywordHits: [HighlightKeywordHit] = [],
                             weights: HighlightWeights = .standard) -> HighlightScores {
        let n = signals.seconds
        var parts: [HighlightCue: [Double]] = [:]
        if let audio = signals.audio, !audio.loudness.isEmpty {
            parts[.action] = action(audio, count: n)
            parts[.intensity] = intensity(audio, count: n)
        }
        if let voice = signals.voice ?? (signals.audio.flatMap { $0.voiced.isEmpty ? nil : $0 }), !voice.loudness.isEmpty {
            parts[.voice] = excitement(voice, count: n)
        }
        if !keywordHits.isEmpty { parts[.keywords] = keywords(keywordHits, count: n) }
        if let video = signals.video {
            if !video.motion.isEmpty {
                parts[.motion] = normalize(fit(video.motion.map(Double.init), n), minimumSpread: 0.04)
            }
            if !video.region.isEmpty {
                parts[.region] = normalize(fit(video.region.map(Double.init), n), minimumSpread: 0.03)
            }
        }
        let used = HighlightCue.allCases.filter { parts[$0] != nil && weights[$0] > 0 }
        let total = used.reduce(0) { $0 + weights[$1] }
        let strongestWeight = used.map { weights[$0] }.max() ?? 1
        var combined = [Double](repeating: 0, count: n)
        if total > 0 {
            for s in 0..<n {
                var mean = 0.0, strongest = 0.0
                for cue in used {
                    let v = parts[cue]![s] * weights[cue]
                    mean += v
                    strongest = max(strongest, v / strongestWeight)
                }
                combined[s] = (1 - strongestShare) * mean / total + strongestShare * strongest
            }
        }
        return HighlightScores(seconds: smooth(combined), parts: parts, keywordHits: keywordHits)
    }

    // The cues.

    static func action(_ a: HighlightAudioFeatures, count n: Int) -> [Double] {
        let rise = normalize(fit(a.transients.map(Double.init), n), minimumSpread: 8)
        // Shots over about three seconds: a burst of fire.
        let shots = fit(a.bursts.map(Double.init), n)
        var window = [Double](repeating: 0, count: n)
        for s in 0..<n { for k in max(0, s - 1)...min(n - 1, s + 1) where n > 0 { window[s] += shots[k] } }
        let burst = normalize(window, minimumSpread: 4)
        return (0..<n).map { max(rise[$0], burst[$0]) }
    }

    static func intensity(_ a: HighlightAudioFeatures, count n: Int) -> [Double] {
        // Mean power over five seconds, in dB.
        let power = fit(a.loudness.map { pow(10, Double($0) / 10) }, n)
        var out = [Double](repeating: -100, count: n)
        for s in 0..<n {
            let lo = max(0, s - 2), hi = min(n - 1, s + 2)
            var sum = 0.0
            for k in lo...hi { sum += power[k] }
            out[s] = 10 * log10(sum / Double(hi - lo + 1) + 1e-10)
        }
        return normalize(out, minimumSpread: 4)
    }

    /// The voice against its own usual level and pitch: louder by 2 dB or more (full at 10 dB), higher by a
    /// semitone or more (full at 6), weighted by how much of the second is voiced.
    static func excitement(_ v: HighlightAudioFeatures, count n: Int) -> [Double] {
        let loud = fit(v.loudness.map(Double.init), n, empty: -100)
        let hasPitch = !v.voiced.isEmpty
        let voiced = fit(v.voiced.map(Double.init), n), pitch = fit(v.pitch.map(Double.init), n)
        var speaking = (0..<n).filter { hasPitch ? voiced[$0] >= 0.15 : loud[$0] > Double(HighlightAudioAnalyzer.floor) }
        if speaking.count < 5 { speaking = Array(0..<n) }
        let baseLevel = median(speaking.map { loud[$0] })
        let basePitch = median(speaking.compactMap { pitch[$0] > 0 ? pitch[$0] : nil })
        return (0..<n).map { s in
            let l = min(max((loud[s] - baseLevel - 2) / 8, 0), 1)
            guard hasPitch else { return l }
            var p = 0.0
            if pitch[s] > 0, basePitch > 0 { p = min(max((12 * log2(pitch[s] / basePitch) - 1) / 5, 0), 1) }
            return (0.55 * l + 0.45 * p) * min(1, voiced[s] * 3)
        }
    }

    static func keywords(_ hits: [HighlightKeywordHit], count n: Int) -> [Double] {
        var out = [Double](repeating: 0, count: n)
        for hit in hits {
            let s = Int(hit.time.seconds)
            guard s >= 0, s < n else { continue }
            out[s] += hit.weight
            if s + 1 < n { out[s + 1] += 0.6 * hit.weight }
        }
        return out.map { min(1, $0) }
    }

    // Helpers.

    /// Scaled 0…1 against the recording itself: its median is 0, its 98th percentile (or the median plus
    /// `minimumSpread`, if more) is 1.
    public static func normalize(_ x: [Double], minimumSpread: Double) -> [Double] {
        guard !x.isEmpty else { return [] }
        let sorted = x.filter(\.isFinite).sorted()
        guard !sorted.isEmpty else { return x.map { _ in 0 } }
        let mid = sorted[sorted.count / 2]
        let high = sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.98))]
        let spread = max(high - mid, minimumSpread, 1e-9)
        return x.map { $0.isFinite ? min(max(($0 - mid) / spread, 0), 1) : 0 }
    }

    static func median(_ x: [Double]) -> Double {
        guard !x.isEmpty else { return 0 }
        let s = x.sorted()
        return s[s.count / 2]
    }

    /// `x` cut or filled (with `empty`) to `n` values.
    static func fit(_ x: [Double], _ n: Int, empty: Double = 0) -> [Double] {
        if x.count >= n { return Array(x.prefix(n)) }
        return x + [Double](repeating: empty, count: n - x.count)
    }

    /// Each second with half of its neighbours' (¼, ½, ¼).
    static func smooth(_ x: [Double]) -> [Double] {
        guard x.count > 2 else { return x }
        return x.indices.map { i in
            let a = x[max(0, i - 1)], b = x[i], c = x[min(x.count - 1, i + 1)]
            return 0.25 * a + 0.5 * b + 0.25 * c
        }
    }
}

// MARK: - Picking the highlights

/// How highlights are picked from the scores.
public struct HighlightSettings: Hashable, Codable, Sendable {
    /// Kept before the moment (the build-up) and after it (the reaction).
    public var padBefore: Time = Time(seconds: 3)
    public var padAfter: Time = Time(seconds: 2)
    /// Highlights shorter are lengthened, longer ones cut around their peak.
    public var minLength: Time = Time(seconds: 4)
    public var maxLength: Time = Time(seconds: 30)
    /// Moments closer than this become one highlight (as long as it stays within `maxLength`).
    public var mergeGap: Time = Time(seconds: 3)
    /// At most this many (the best ones); nil: every one above the threshold.
    public var maxCount: Int? = 10
    /// The score a moment needs, 0…1; nil: worked out from the recording (its mean plus 1.5 standard
    /// deviations, 0.25…0.8).
    public var threshold: Double? = nil

    public init(padBefore: Time = Time(seconds: 3), padAfter: Time = Time(seconds: 2), minLength: Time = Time(seconds: 4),
                maxLength: Time = Time(seconds: 30), mergeGap: Time = Time(seconds: 3), maxCount: Int? = 10,
                threshold: Double? = nil) {
        self.padBefore = padBefore; self.padAfter = padAfter; self.minLength = minLength; self.maxLength = maxLength
        self.mergeGap = mergeGap; self.maxCount = maxCount; self.threshold = threshold
    }

    public static let standard = HighlightSettings()

    /// Usable values: pads 0…30 s, a length of 1 s…10 min with the minimum not above the maximum, a gap of
    /// 0…60 s, a count of at least 1, a threshold of 0…1.
    public var clamped: HighlightSettings {
        var s = self
        s.padBefore = padBefore.clamped(.zero, Time(seconds: 30))
        s.padAfter = padAfter.clamped(.zero, Time(seconds: 30))
        s.maxLength = maxLength.clamped(Time(seconds: 1), Time(seconds: 600))
        s.minLength = minLength.clamped(Time(seconds: 1), s.maxLength)
        s.mergeGap = mergeGap.clamped(.zero, Time(seconds: 60))
        s.maxCount = maxCount.map { max(1, $0) }
        s.threshold = threshold.map { $0.isFinite ? min(max($0, 0), 1) : 0.5 }
        return s
    }
}

/// One highlight of a recording, in its own time.
public struct Highlight: Hashable, Codable, Sendable {
    public var range: TimeRange
    /// The best moment in it.
    public var peak: Time
    /// Its peak's score, 0…1.
    public var score: Double
    /// The cues that show it (their part at the peak's moment ½ or more), strongest first.
    public var cues: [HighlightCue]
    /// The excited words heard in it.
    public var keywords: [String]

    public init(range: TimeRange, peak: Time, score: Double, cues: [HighlightCue] = [], keywords: [String] = []) {
        self.range = range; self.peak = peak; self.score = score; self.cues = cues; self.keywords = keywords
    }

    /// "Action, Voice · “clutch”", for a list or a marker's note.
    public var summary: String {
        var text = cues.map(\.title).joined(separator: ", ")
        if !keywords.isEmpty {
            let words = keywords.prefix(3).map { "“\($0)”" }.joined(separator: " ")
            text += text.isEmpty ? words : " · " + words
        }
        return text
    }
}

public enum HighlightFinder {
    /// The threshold `HighlightSettings.threshold` nil means for these scores.
    public static func automaticThreshold(_ scores: [Double]) -> Double {
        guard !scores.isEmpty else { return 0.5 }
        let mean = scores.reduce(0, +) / Double(scores.count)
        let variance = scores.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(scores.count)
        return min(max(mean + 1.5 * variance.squareRoot(), 0.25), 0.8)
    }

    /// The highlights in the scores, in time order: peaks above the threshold, best first (non-maximum
    /// suppression: a peak near a better one joins it while that stays within `maxLength`, or is dropped), each
    /// from where its score falls under half its peak, padded, kept within `minLength`…`maxLength`, never
    /// overlapping, inside `within` (default: the whole recording, `duration` long) and on frames of `frameRate`.
    public static func find(_ scores: HighlightScores, duration: Time, settings: HighlightSettings = .standard,
                            within: TimeRange? = nil, frameRate: FrameRate? = nil) -> [Highlight] {
        let s = settings.clamped
        let score = scores.seconds
        let bounds = TimeRange(start: max(.zero, within?.start ?? .zero), end: min(duration, within?.end ?? duration))
        guard !score.isEmpty, bounds.duration > .zero else { return [] }
        let lo = max(0, Int(bounds.start.seconds)), hi = min(score.count, Int(bounds.end.seconds.rounded(.up)))
        guard hi > lo else { return [] }
        let inside = Array(score[lo..<hi])
        let threshold = max(0.05, s.threshold ?? automaticThreshold(inside))

        // Peaks: above the threshold, higher than the second before, not lower than the one after.
        var peaks: [Int] = []
        for i in lo..<hi where score[i] >= threshold {
            let left = i > lo ? score[i - 1] : -1, right = i + 1 < hi ? score[i + 1] : -1
            if score[i] > left && score[i] >= right { peaks.append(i) }
        }
        peaks.sort { score[$0] != score[$1] ? score[$0] > score[$1] : $0 < $1 }

        struct Pick { var start: Double; var end: Double; var peak: Int; var core: ClosedRange<Int> }
        let before = s.padBefore.seconds, after = s.padAfter.seconds, gap = s.mergeGap.seconds
        let maxLen = s.maxLength.seconds, minLen = s.minLength.seconds
        let first = bounds.start.seconds, last = bounds.end.seconds
        var picks: [Pick] = []
        for p in peaks {
            if let cap = s.maxCount, picks.count >= cap { break }
            if picks.contains(where: { $0.core.contains(p) || (Double(p) >= $0.start && Double(p) < $0.end) }) { continue }
            let floor = max(threshold * 0.75, score[p] * 0.5)
            var l = p, r = p
            while l > lo, score[l - 1] >= floor { l -= 1 }
            while r + 1 < hi, score[r + 1] >= floor { r += 1 }
            var pick = Pick(start: max(first, Double(l) - before), end: min(last, Double(r + 1) + after), peak: p, core: l...r)
            // Join a better highlight it is near, when the two fit in one.
            if let k = picks.firstIndex(where: { pick.start < $0.end + gap && $0.start < pick.end + gap }) {
                let start = min(picks[k].start, pick.start), end = max(picks[k].end, pick.end)
                if end - start <= maxLen {
                    picks[k].start = start; picks[k].end = end
                    picks[k].core = min(picks[k].core.lowerBound, l)...max(picks[k].core.upperBound, r)
                }
                continue
            }
            pick.start = min(pick.start, pick.end)
            picks.append(pick)
        }

        // Lengths, then no overlaps.
        for i in picks.indices {
            var a = picks[i].start, b = picks[i].end
            let peak = Double(picks[i].peak) + 0.5
            if b - a > maxLen {
                // Cut around the peak, with the build-up's share before it.
                let share = before + after > 0 ? before / (before + after) : 0.5
                a = min(max(peak - maxLen * max(share, 0.3), a), b - maxLen)
                b = a + maxLen
            }
            if b - a < minLen {
                let extra = minLen - (b - a)
                a -= extra / 2; b += extra / 2
                if a < first { b += first - a; a = first }
                if b > last { a -= b - last; b = last }
                a = max(first, a)
            }
            picks[i].start = a; picks[i].end = b
        }
        picks.sort { $0.start < $1.start }
        var merged: [Pick] = []
        for pick in picks {
            guard var prev = merged.last, pick.start < prev.end else { merged.append(pick); continue }
            if max(prev.end, pick.end) - prev.start <= maxLen {
                prev.end = max(prev.end, pick.end)
                prev.core = min(prev.core.lowerBound, pick.core.lowerBound)...max(prev.core.upperBound, pick.core.upperBound)
                if score[pick.peak] > score[prev.peak] { prev.peak = pick.peak }
                merged[merged.count - 1] = prev
            } else {
                let cut = (prev.end + pick.start) / 2
                merged[merged.count - 1].end = cut
                var next = pick
                next.start = cut
                merged.append(next)
            }
        }

        var previousEnd = bounds.start
        return merged.compactMap { pick in
            var start = Time(seconds: pick.start), end = Time(seconds: pick.end)
            if let rate = frameRate { start = rate.floor(start); end = rate.ceil(end) }
            start = max(bounds.start, previousEnd, start); end = min(bounds.end, end)
            guard end > start else { return nil }
            previousEnd = end
            let peakTime = min(max(Time(seconds: Double(pick.peak) + 0.5), start), end)
            var cues: [(HighlightCue, Double)] = []
            for cue in HighlightCue.allCases {
                guard let part = scores.parts[cue] else { continue }
                var best = 0.0
                for i in pick.core where i < part.count { best = max(best, part[i]) }
                if best >= 0.5 { cues.append((cue, best)) }
            }
            cues.sort { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.rawValue < $1.0.rawValue }
            var words: [String] = []
            for hit in scores.keywordHits where hit.time >= start && hit.time < end && hit.weight >= 0.5 {
                if !words.contains(hit.phrase) { words.append(hit.phrase) }
            }
            return Highlight(range: TimeRange(start: start, end: end), peak: peakTime, score: score[pick.peak],
                             cues: cues.map(\.0), keywords: words)
        }
    }
}

// MARK: - Using highlights in the project

public enum HighlightError: Error, Equatable {
    /// No highlight was given (or none fits the media).
    case noHighlights
    /// None of the highlights is played by a clip on the timeline (for markers).
    case notOnTimeline
}

extension Project {
    /// The bin highlight subclips go in (a new one each time: "Highlights", "Highlights 2"…).
    public static let highlightBinName = "Highlights"

    /// Puts a marker "Highlight 1", "Highlight 2"… (numbered in the highlights' order) where each highlight of a
    /// media file starts on the timeline: in every clip of that file (only `clipIDs` when given) that plays part of
    /// it, at the first frame of that part. Linked picture and sound give one marker; a frame that already has a
    /// marker gets none. Gives the markers added. `noSuchMedia`; `HighlightError.notOnTimeline` when none was added.
    @discardableResult
    public mutating func addHighlightMarkers(_ highlights: [Highlight], mediaID: UUID, clipIDs: Set<UUID>? = nil,
                                             color: MarkerColor = .red) throws -> [Marker] {
        guard mediaItem(mediaID) != nil else { throw EditError.noSuchMedia }
        guard !highlights.isEmpty else { throw HighlightError.noHighlights }
        let rate = settings.frameRate
        var taken = Set(markers.map { rate.snap($0.time) })
        var places: [(time: Time, n: Int, note: String)] = []
        for (n, h) in highlights.enumerated() {
            for track in tracks {
                for clip in track.clips where clip.mediaID == mediaID && !clip.freeze {
                    if let only = clipIDs, !only.contains(clip.id) { continue }
                    let piece = clip.sourceRange
                    let a = max(piece.start, h.range.start), b = min(piece.end, h.range.end)
                    guard b > a else { continue }
                    let t1 = clip.timelineTime(atSource: a), t2 = clip.timelineTime(atSource: b - Time(flicks: 1))
                    let t = rate.snap(min(t1, t2)).clamped(clip.start, max(clip.start, clip.end - rate.frame))
                    places.append((t, n, h.summary))
                }
            }
        }
        var added: [Marker] = []
        for place in places.sorted(by: { ($0.n, $0.time) < ($1.n, $1.time) }) where taken.insert(place.time).inserted {
            added.append(addMarker(at: place.time, name: "Highlight \(place.n + 1)", color: color))
        }
        guard !added.isEmpty else { throw HighlightError.notOnTimeline }
        return added
    }

    /// Makes a subclip of each highlight of a media file, "Highlight 1"…, in a new bin "Highlights" next to the
    /// media in the Project panel. `HighlightError.noHighlights` when there are none or none fits the media.
    @discardableResult
    public mutating func makeHighlightSubclips(_ highlights: [Highlight], mediaID: UUID, binName: String = Project.highlightBinName,
                                               addedAt: Date? = nil) throws -> (bin: UUID?, subclips: [UUID]) {
        guard !highlights.isEmpty else { throw HighlightError.noHighlights }
        let made = try makeSubclips(of: mediaID, ranges: highlights.map(\.range),
                                    names: highlights.indices.map { "Highlight \($0 + 1)" }, inNewBin: binName, addedAt: addedAt)
        guard !made.subclips.isEmpty else { throw HighlightError.noHighlights }
        return made
    }

    /// A new sequence with the highlights of a media file back to back, in the order given (sort by time for the
    /// recording's order), each as the file is placed (`insert(media:)`: a video with sound gets its sound linked
    /// on an audio track), with a cross dissolve of `crossfade` between them on the picture and the sound (none
    /// at zero). Named `name` or "<media> highlights". Gives the sequence's id, which is also its media item's
    /// id: put it on a timeline with `insert(media:)` or open it. Works on the whole project (not a view of an
    /// open nested sequence: `NestError.noSuchSequence`). `noSuchMedia` for a file that isn't a video or sound;
    /// `HighlightError.noHighlights` when none fits the media.
    @discardableResult
    public mutating func assembleHighlights(_ highlights: [Highlight], mediaID: UUID, name: String? = nil,
                                            crossfade: Time = .zero) throws -> UUID {
        guard let item = mediaItem(mediaID), item.kind == .video || item.kind == .audio, item.duration >= frame else {
            throw EditError.noSuchMedia
        }
        guard focusedSequence == nil else { throw NestError.noSuchSequence }
        let rate = settings.frameRate
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let seq = NestedSequence(name: trimmed.isEmpty ? "\(item.name) highlights" : trimmed,
                                 tracks: [Track(kind: item.kind == .video ? .video : .audio,
                                                name: item.kind == .video ? "Video 1" : "Audio 1")])
        return try transact { p in
            p.nested.append(seq)
            p.media.append(MediaItem(id: seq.id, name: seq.name, kind: .sequence, fileName: "", duration: .zero,
                                     hasAudio: item.kind == .audio || item.hasAudio))
            guard var view = p.focused(on: seq.id), let m = view.media.firstIndex(where: { $0.id == mediaID }) else {
                throw NestError.noSuchSequence
            }
            let main = view.tracks[0].id
            var placed: [UUID] = []
            for h in highlights {
                let start = rate.snap(max(.zero, h.range.start))
                let end = min(item.duration, h.range.end)
                guard end - start >= rate.frame else { continue }
                let length = Time(flicks: view.frames(in: end - start, speed: 1) * view.frame.flicks)
                guard length >= view.frame else { continue }
                // Placed as the whole file is (track choice, sound link), on a copy of the media item as long as the
                // highlight, then shown from the highlight's start (as subclips are placed).
                let at = try view.tracks[view.trackIndex(main)].end
                view.media[m].duration = length
                let clip = try view.insert(media: mediaID, inTrack: main, at: at, mode: .nearestFree)
                view.media[m] = item
                for c in view.linkedClips(of: clip.id) {
                    guard let loc = view.locate(c.id) else { continue }
                    view.tracks[loc.track].clips[loc.clip].sourceStart = start
                }
                placed.append(clip.id)
            }
            guard !placed.isEmpty else { throw HighlightError.noHighlights }
            if crossfade > .zero {
                for id in placed.dropFirst() {
                    for c in view.linkedClips(of: id) {
                        try? view.setTransition(c.id, Transition(kind: .crossDissolve, duration: crossfade))
                    }
                }
            }
            p.absorb(view)
            return seq.id
        }
    }
}
