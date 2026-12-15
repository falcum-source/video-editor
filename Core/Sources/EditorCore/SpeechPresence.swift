import Foundation

/// A quick look at a stretch of sound for whether someone may be talking in it, before (and after) the speech
/// recogniser listens: so captions can tell "nothing to hear" apart from "something like speech that wasn't made
/// out", instead of always saying there was no speech.
///
/// The sound is narrowed to the speech band (300–3400 Hz) and looked at in 20 ms frames. Frames with sound in that
/// band count as active; stretches where that sound rises and falls like syllables (its level in each second
/// spreads by several decibels) count as speech-like. Steady sound (a hum, wind, a held note) doesn't; music and
/// game sound can, so this says "may have speech", never "has speech".
public struct SpeechPresence: Hashable, Sendable {
    /// The loudest 20 ms frame of the whole signal, in dBFS (−160 for silence).
    public var loudestDB: Double
    /// How long it has sound in the speech band.
    public var activeSeconds: Double
    /// How long that sound rises and falls like syllables.
    public var speechLikeSeconds: Double
    /// How long was looked at.
    public var seconds: Double

    public init(loudestDB: Double = -160, activeSeconds: Double = 0, speechLikeSeconds: Double = 0, seconds: Double = 0) {
        self.loudestDB = loudestDB; self.activeSeconds = activeSeconds
        self.speechLikeSeconds = speechLikeSeconds; self.seconds = seconds
    }

    /// Nothing to hear: no frame above −60 dBFS.
    public var isSilent: Bool { loudestDB < SpeechPresence.silenceDB }
    /// Something in it may be someone talking (a second or more that rises and falls like speech).
    public var mayHaveSpeech: Bool { speechLikeSeconds >= 1 }

    static let silenceDB = -60.0
    /// Speech-band sound quieter than this isn't counted (far below a voice at any normal level).
    static let activeDB = -50.0
    static let frameSeconds = 0.02
    /// The spread (standard deviation, in dB) of a second's speech-band level above which it counts as speech-like.
    static let syllableSpreadDB = 4.0

    /// Several stretches as one.
    public static func combined(_ parts: [SpeechPresence]) -> SpeechPresence {
        parts.reduce(SpeechPresence()) { sum, part in
            SpeechPresence(loudestDB: max(sum.loudestDB, part.loudestDB), activeSeconds: sum.activeSeconds + part.activeSeconds,
                           speechLikeSeconds: sum.speechLikeSeconds + part.speechLikeSeconds,
                           seconds: sum.seconds + part.seconds)
        }
    }

    /// Looks at mono samples (−1…1) at a sample rate.
    public static func analyze(_ samples: [Float], sampleRate: Double) -> SpeechPresence {
        guard sampleRate > 0, !samples.isEmpty else { return SpeechPresence() }
        let frame = max(1, Int((sampleRate * frameSeconds).rounded()))
        // Two of each, for steep edges: a loud rumble or hiss shouldn't count as the band's.
        var high = [Biquad.highPass(300, sampleRate: sampleRate), Biquad.highPass(300, sampleRate: sampleRate)]
        var low = [Biquad.lowPass(min(3400, sampleRate * 0.45), sampleRate: sampleRate),
                   Biquad.lowPass(min(3400, sampleRate * 0.45), sampleRate: sampleRate)]
        var levels: [Double] = []   // each frame's speech-band level, dBFS
        levels.reserveCapacity(samples.count / frame + 1)
        var loudest = -160.0
        var i = 0
        while i < samples.count {
            let end = min(samples.count, i + frame)
            var all = 0.0, band = 0.0
            for j in i..<end {
                var x = Double(samples[j])
                if !x.isFinite { x = 0 }
                all += x * x
                let y = low[1].run(low[0].run(high[1].run(high[0].run(x))))
                band += y * y
            }
            let n = Double(end - i)
            loudest = max(loudest, decibels(all / n))
            levels.append(decibels(band / n))
            i = end
        }
        let active = levels.filter { $0 > activeDB }.count
        // Speech-like: one-second windows (half overlapping) whose active frames' levels spread widely.
        let window = max(1, Int((1 / frameSeconds).rounded()))
        var speechFrames = Set<Int>()
        var start = 0
        while start < levels.count {
            let range = start..<min(levels.count, start + window)
            let loud = range.filter { levels[$0] > activeDB }
            // Syllables need some sound and some pauses between them.
            if loud.count >= window / 5 {
                let values = range.map { max(levels[$0], activeDB - 10) }
                let mean = values.reduce(0, +) / Double(values.count)
                let spread = (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)).squareRoot()
                if spread >= syllableSpreadDB { speechFrames.formUnion(loud) }
            }
            start += max(1, window / 2)
        }
        let seconds = Double(samples.count) / sampleRate
        return SpeechPresence(loudestDB: loudest, activeSeconds: Double(active) * frameSeconds,
                              speechLikeSeconds: Double(speechFrames.count) * frameSeconds, seconds: seconds)
    }

    static func decibels(_ meanSquare: Double) -> Double {
        meanSquare > 1e-16 ? 10 * log10(meanSquare) : -160
    }
}

/// A second-order filter (RBJ's cookbook).
private struct Biquad {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0

    static func highPass(_ f: Double, sampleRate: Double) -> Biquad { make(f, sampleRate, high: true) }
    static func lowPass(_ f: Double, sampleRate: Double) -> Biquad { make(f, sampleRate, high: false) }

    private static func make(_ f: Double, _ rate: Double, high: Bool) -> Biquad {
        let w = 2 * Double.pi * f / rate
        let alpha = sin(w) / (2 * 0.7071)
        let c = cos(w)
        let a0 = 1 + alpha
        var q = Biquad()
        if high {
            q.b0 = (1 + c) / 2 / a0; q.b1 = -(1 + c) / a0; q.b2 = (1 + c) / 2 / a0
        } else {
            q.b0 = (1 - c) / 2 / a0; q.b1 = (1 - c) / a0; q.b2 = (1 - c) / 2 / a0
        }
        q.a1 = -2 * c / a0; q.a2 = (1 - alpha) / a0
        return q
    }

    mutating func run(_ x: Double) -> Double {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x; y2 = y1; y1 = y
        return y
    }
}
