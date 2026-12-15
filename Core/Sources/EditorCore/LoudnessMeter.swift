import Foundation

// Loudness as EBU R128 and ITU-R BS.1770-4 measure it: K-weighting, gated integrated loudness (LUFS), momentary
// (400 ms) and short-term (3 s) loudness, loudness range (EBU Tech 3342) and true peak (4× oversampled). Plain
// Swift so the iPhone app and other ports measure the same way; the app feeds it the mixed sound.

// MARK: Second-order filters

/// One second-order filter section, normalised so a0 = 1: y = b0·x + b1·x₁ + b2·x₂ − a1·y₁ − a2·y₂.
public struct BiquadSection: Hashable, Sendable {
    public var b0: Double, b1: Double, b2: Double, a1: Double, a2: Double

    public init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        self.b0 = b0; self.b1 = b1; self.b2 = b2; self.a1 = a1; self.a2 = a2
    }

    public static let identity = BiquadSection(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)

    /// How much it passes (linear) at a frequency.
    public func magnitude(at frequency: Double, sampleRate: Double) -> Double {
        let w = 2 * Double.pi * frequency / sampleRate
        // H(e^jw) = (b0 + b1 e^-jw + b2 e^-2jw) / (1 + a1 e^-jw + a2 e^-2jw)
        let nr = b0 + b1 * cos(w) + b2 * cos(2 * w), ni = -(b1 * sin(w) + b2 * sin(2 * w))
        let dr = 1 + a1 * cos(w) + a2 * cos(2 * w), di = -(a1 * sin(w) + a2 * sin(2 * w))
        return sqrt((nr * nr + ni * ni) / max(dr * dr + di * di, .leastNonzeroMagnitude))
    }

    /// A narrow cut at one frequency (audio EQ cookbook), `q` = frequency / bandwidth.
    public static func notch(frequency: Double, q: Double, sampleRate: Double) -> BiquadSection {
        let w = 2 * Double.pi * min(max(frequency, 1), sampleRate * 0.49) / sampleRate
        let alpha = sin(w) / (2 * max(q, 0.05)), a0 = 1 + alpha
        return BiquadSection(b0: 1 / a0, b1: -2 * cos(w) / a0, b2: 1 / a0, a1: -2 * cos(w) / a0, a2: (1 - alpha) / a0)
    }

    /// 12 dB per octave high pass (audio EQ cookbook).
    public static func highPass(frequency: Double, q: Double = 0.7071, sampleRate: Double) -> BiquadSection {
        let w = 2 * Double.pi * min(max(frequency, 1), sampleRate * 0.49) / sampleRate
        let c = cos(w), alpha = sin(w) / (2 * max(q, 0.05)), a0 = 1 + alpha
        return BiquadSection(b0: (1 + c) / 2 / a0, b1: -(1 + c) / a0, b2: (1 + c) / 2 / a0,
                             a1: -2 * c / a0, a2: (1 - alpha) / a0)
    }

    /// High shelf, slope 1 (audio EQ cookbook): `gain` dB above `frequency`.
    public static func highShelf(frequency: Double, gain: Double, sampleRate: Double) -> BiquadSection {
        let w = 2 * Double.pi * min(max(frequency, 1), sampleRate * 0.49) / sampleRate
        let c = cos(w), a = pow(10, gain / 40)
        let s = 2 * sqrt(a) * sin(w) / 2 * sqrt(2.0)
        let a0 = (a + 1) - (a - 1) * c + s
        return BiquadSection(b0: a * ((a + 1) + (a - 1) * c + s) / a0, b1: -2 * a * ((a - 1) + (a + 1) * c) / a0,
                             b2: a * ((a + 1) + (a - 1) * c - s) / a0,
                             a1: 2 * ((a - 1) - (a + 1) * c) / a0, a2: ((a + 1) - (a - 1) * c - s) / a0)
    }

    /// Band pass with 0 dB at its centre (audio EQ cookbook).
    public static func bandPass(frequency: Double, q: Double, sampleRate: Double) -> BiquadSection {
        let w = 2 * Double.pi * min(max(frequency, 1), sampleRate * 0.49) / sampleRate
        let alpha = sin(w) / (2 * max(q, 0.05)), a0 = 1 + alpha
        return BiquadSection(b0: alpha / a0, b1: 0, b2: -alpha / a0, a1: -2 * cos(w) / a0, a2: (1 - alpha) / a0)
    }
}

/// A section's memory for one channel (transposed direct form II, in doubles so low frequencies stay clean).
public struct BiquadMemory: Hashable, Sendable {
    public var z1 = 0.0, z2 = 0.0
    public init() {}

    @inline(__always)
    public mutating func run(_ x: Double, _ s: BiquadSection) -> Double {
        let y = s.b0 * x + z1
        z1 = s.b1 * x - s.a1 * y + z2
        z2 = s.b2 * x - s.a2 * y
        return y
    }
}

// MARK: K-weighting

/// BS.1770's K-weighting: a high shelf (+4 dB above about 1.7 kHz, the head) and a high pass at about 38 Hz.
/// The standard gives coefficients for 48 kHz only; these come from the analogue designs behind them (as
/// libebur128 does), so any sample rate works and 48 kHz matches the standard's numbers.
public enum KWeighting {
    public static func shelf(sampleRate: Double) -> BiquadSection {
        let f0 = 1681.974450955533, gain = 3.999843853973347, q = 0.7071752369554196
        let k = tan(Double.pi * f0 / sampleRate)
        let vh = pow(10, gain / 20), vb = pow(vh, 0.4996667741545416)
        let a0 = 1 + k / q + k * k
        return BiquadSection(b0: (vh + vb * k / q + k * k) / a0, b1: 2 * (k * k - vh) / a0,
                             b2: (vh - vb * k / q + k * k) / a0,
                             a1: 2 * (k * k - 1) / a0, a2: (1 - k / q + k * k) / a0)
    }

    public static func highPass(sampleRate: Double) -> BiquadSection {
        let f0 = 38.13547087602444, q = 0.5003270373238773
        let k = tan(Double.pi * f0 / sampleRate)
        let a0 = 1 + k / q + k * k
        return BiquadSection(b0: 1, b1: -2, b2: 1, a1: 2 * (k * k - 1) / a0, a2: (1 - k / q + k * k) / a0)
    }

    /// The weight of each channel in the sum (BS.1770 table 3): 1 for left, right and centre, 1.41 for the
    /// surrounds, none for the LFE. Channel orders: 1 mono, 2 L R, 3 L R C, 4 L R Ls Rs, 5 L R C Ls Rs,
    /// 6 L R C LFE Ls Rs (5.1); more than 6: 1 each.
    public static func channelWeights(_ channels: Int) -> [Double] {
        switch channels {
        case ..<1: return []
        case 4: return [1, 1, 1.41, 1.41]
        case 5: return [1, 1, 1, 1.41, 1.41]
        case 6: return [1, 1, 1, 0, 1.41, 1.41]
        default: return Array(repeating: 1, count: channels)
        }
    }
}

/// Loudness from a mean square (already K-weighted and channel-weighted): −0.691 + 10·log10(z). −∞ for silence.
@inline(__always) public func lufs(meanSquare z: Double) -> Double {
    z > 0 ? -0.691 + 10 * log10(z) : -.infinity
}

/// The mean square a loudness stands for (the inverse of `lufs(meanSquare:)`).
@inline(__always) public func meanSquare(lufs l: Double) -> Double { l.isFinite ? pow(10, (l + 0.691) / 10) : 0 }

// MARK: True peak

/// The 4× oversampling interpolator of BS.1770-4 annex 2: 48 taps as four phases of 12. Each new sample gives
/// four points between it and the one before; the largest of them is the true peak there. Its points lag the
/// samples by about six samples (`TruePeakDetector.delay`).
public final class TruePeakDetector {
    static let phases: [[Double]] = [
        [0.0017089843750, 0.0109863281250, -0.0196533203125, 0.0332031250000, -0.0594482421875, 0.1373291015625,
         0.9721679687500, -0.1022949218750, 0.0476074218750, -0.0266113281250, 0.0148925781250, -0.0083007812500],
        [-0.0291748046875, 0.0292968750000, -0.0517578125000, 0.0891113281250, -0.1665039062500, 0.4650878906250,
         0.7797851562500, -0.2003173828125, 0.1015625000000, -0.0582275390625, 0.0330810546875, -0.0189208984375],
        [-0.0189208984375, 0.0330810546875, -0.0582275390625, 0.1015625000000, -0.2003173828125, 0.7797851562500,
         0.4650878906250, -0.1665039062500, 0.0891113281250, -0.0517578125000, 0.0292968750000, -0.0291748046875],
        [-0.0083007812500, 0.0148925781250, -0.0266113281250, 0.0476074218750, -0.1022949218750, 0.9721679687500,
         0.1373291015625, -0.0594482421875, 0.0332031250000, -0.0196533203125, 0.0109863281250, 0.0017089843750],
    ]
    public static let taps = 12
    /// How many samples the interpolated points lag the newest sample, about.
    public static let delay = 6

    public let channels: Int
    /// The last 12 samples of each channel, twice over (a ring read without wrapping).
    private let history: UnsafeMutablePointer<Double>
    private var position = 0
    private let coefficients: UnsafeMutablePointer<Double>

    public init(channels: Int) {
        self.channels = max(1, channels)
        history = .allocate(capacity: self.channels * 2 * Self.taps)
        history.initialize(repeating: 0, count: self.channels * 2 * Self.taps)
        coefficients = .allocate(capacity: 4 * Self.taps)
        for p in 0..<4 { for i in 0..<Self.taps { coefficients[p * Self.taps + i] = Self.phases[p][i] } }
    }

    deinit { history.deallocate(); coefficients.deallocate() }

    public func reset() {
        history.update(repeating: 0, count: channels * 2 * Self.taps)
        position = 0
    }

    /// Takes the next sample of a channel (call `advance()` once all channels of a frame are in) and gives the
    /// largest absolute value of the four interpolated points.
    @inline(__always)
    public func push(_ x: Float, channel c: Int) -> Double {
        let base = history + c * 2 * Self.taps
        let v = Double(x)
        // Newest first: written at `position` and `position + taps`, read from `position` on.
        base[position] = v
        base[position + Self.taps] = v
        let h = base + position
        var peak = 0.0
        for p in 0..<4 {
            let k = coefficients + p * Self.taps
            var sum = 0.0
            for i in 0..<Self.taps { sum += k[i] * h[i] }
            peak = max(peak, abs(sum))
        }
        return peak
    }

    /// Moves on to the next frame.
    @inline(__always)
    public func advance() {
        position = position == 0 ? Self.taps - 1 : position - 1
    }
}

// MARK: Loudness meter

/// Measures loudness as sound goes through it. Feed it the mixed sound in order; read the values any time.
/// With `keepsHistory` (the default) it keeps one number per 100 ms for the integrated loudness and range
/// (about 300 kB an hour); without, only momentary, short-term and peaks, and `process` never allocates (for an
/// audio thread).
public final class LoudnessMeter {
    public let sampleRate: Double
    public let channels: Int
    public let keepsHistory: Bool
    /// Whether the true peak is measured (48 multiplications a sample per channel: a live meter can leave it out).
    public let measuresTruePeak: Bool
    /// Samples in 100 ms.
    public let blockLength: Int

    private let weights: [Double]
    private let shelf: BiquadSection, highPass: BiquadSection
    private var shelfMemory: [BiquadMemory], highPassMemory: [BiquadMemory]
    private var sums: [Double]
    private var inBlock = 0
    /// The last 30 blocks' weighted mean squares (3 s), a ring.
    private var recent = [Double](repeating: 0, count: 30)
    private var recentCount = 0
    private var recentNext = 0
    /// Every 100 ms block's weighted mean square, from the start.
    public private(set) var blocks: [Double] = []
    private let peakDetector: TruePeakDetector
    private var truePeakLinear = 0.0
    private var samplePeakLinear = 0.0
    public private(set) var maxMomentary = -Double.infinity
    public private(set) var maxShortTerm = -Double.infinity
    public private(set) var frames = 0

    public init(sampleRate: Double, channels: Int, keepsHistory: Bool = true, truePeak: Bool = true) {
        self.sampleRate = sampleRate
        measuresTruePeak = truePeak
        self.channels = max(1, channels)
        self.keepsHistory = keepsHistory
        blockLength = max(1, Int((sampleRate / 10).rounded()))
        weights = KWeighting.channelWeights(self.channels)
        shelf = KWeighting.shelf(sampleRate: sampleRate)
        highPass = KWeighting.highPass(sampleRate: sampleRate)
        shelfMemory = Array(repeating: BiquadMemory(), count: self.channels)
        highPassMemory = Array(repeating: BiquadMemory(), count: self.channels)
        sums = Array(repeating: 0, count: self.channels)
        peakDetector = TruePeakDetector(channels: self.channels)
        if keepsHistory { blocks.reserveCapacity(36_000) }
    }

    public func reset() {
        for c in 0..<channels { shelfMemory[c] = BiquadMemory(); highPassMemory[c] = BiquadMemory(); sums[c] = 0 }
        inBlock = 0
        for i in 0..<recent.count { recent[i] = 0 }
        recentCount = 0; recentNext = 0
        if keepsHistory { blocks.removeAll(keepingCapacity: true) }
        peakDetector.reset()
        truePeakLinear = 0; samplePeakLinear = 0
        maxMomentary = -.infinity; maxShortTerm = -.infinity
        frames = 0
    }

    /// `frames` frames of interleaved sound with `channels` channels.
    public func process(interleaved samples: UnsafePointer<Float>, frames count: Int) {
        for f in 0..<count {
            let frame = samples + f * channels
            for c in 0..<channels { sample(frame[c], channel: c) }
            endFrame()
        }
    }

    /// `frames` frames of separate channels (at least `channels` pointers).
    public func process(planar: UnsafePointer<UnsafeMutablePointer<Float>>, frames count: Int) {
        for f in 0..<count {
            for c in 0..<channels { sample(planar[c][f], channel: c) }
            endFrame()
        }
    }

    /// Interleaved sound in an array, for tests and small jobs.
    public func process(_ interleaved: [Float]) {
        interleaved.withUnsafeBufferPointer { b in
            guard let base = b.baseAddress else { return }
            process(interleaved: base, frames: b.count / channels)
        }
    }

    @inline(__always)
    private func sample(_ x: Float, channel c: Int) {
        let v = Double(x)
        let y = highPassMemory[c].run(shelfMemory[c].run(v, shelf), highPass)
        sums[c] += y * y
        samplePeakLinear = max(samplePeakLinear, abs(v))
        if measuresTruePeak { truePeakLinear = max(truePeakLinear, peakDetector.push(x, channel: c)) }
    }

    @inline(__always)
    private func endFrame() {
        if measuresTruePeak { peakDetector.advance() }
        frames += 1
        inBlock += 1
        guard inBlock == blockLength else { return }
        var z = 0.0
        for c in 0..<channels {
            z += weights[c] * sums[c] / Double(blockLength)
            sums[c] = 0
        }
        inBlock = 0
        recent[recentNext] = z
        recentNext = (recentNext + 1) % recent.count
        recentCount = min(recentCount + 1, recent.count)
        if keepsHistory { blocks.append(z) }
        // The windows count only once they are full.
        if recentCount >= 4 { maxMomentary = max(maxMomentary, momentary) }
        if recentCount >= 30 { maxShortTerm = max(maxShortTerm, shortTerm) }
    }

    private func meanOfLast(_ n: Int) -> Double {
        var sum = 0.0
        for i in 1...n { sum += recent[(recentNext - i + recent.count * 2) % recent.count] }
        return sum / Double(n)
    }

    /// LUFS over the last 400 ms (the time before the start counts as silence).
    public var momentary: Double { lufs(meanSquare: meanOfLast(4)) }
    /// LUFS over the last 3 s.
    public var shortTerm: Double { lufs(meanSquare: meanOfLast(30)) }
    /// dBTP, −∞ for silence (the sample peak when the true peak isn't measured).
    public var truePeak: Double {
        let p = max(truePeakLinear, samplePeakLinear)
        return p > 0 ? 20 * log10(p) : -.infinity
    }
    /// dBFS of the largest sample.
    public var samplePeak: Double { samplePeakLinear > 0 ? 20 * log10(samplePeakLinear) : -.infinity }

    /// Gated integrated loudness (needs `keepsHistory`).
    public var integrated: Double { Loudness.integrated(blocks: blocks) }
    /// EBU Tech 3342 loudness range in LU (needs `keepsHistory`).
    public var loudnessRange: Double { Loudness.range(blocks: blocks) }

    public var report: LoudnessReport {
        func value(_ v: Double) -> Double? { v.isFinite ? v : nil }
        return LoudnessReport(integrated: value(integrated), loudnessRange: loudnessRange,
                              truePeak: value(truePeak), samplePeak: value(samplePeak),
                              maxMomentary: value(maxMomentary), maxShortTerm: value(maxShortTerm),
                              seconds: Double(frames) / sampleRate)
    }
}

/// The gating maths, from 100 ms blocks of weighted mean squares.
public enum Loudness {
    public static let absoluteGate = -70.0
    public static let relativeGate = -10.0
    public static let rangeRelativeGate = -20.0

    /// BS.1770-4: 400 ms gating blocks every 100 ms; the blocks above −70 LUFS, then those above (their mean −
    /// 10 LU); the mean of what is left. −∞ when nothing passes.
    public static func integrated(blocks: [Double]) -> Double {
        let windows = sliding(blocks, length: 4)
        let threshold = meanSquare(lufs: absoluteGate)
        let loud = windows.filter { $0 > threshold }
        guard !loud.isEmpty else { return -.infinity }
        let relative = meanSquare(lufs: lufs(meanSquare: mean(loud)) + relativeGate)
        let kept = loud.filter { $0 > relative }
        return kept.isEmpty ? -.infinity : lufs(meanSquare: mean(kept))
    }

    /// EBU Tech 3342: 3 s short-term loudness every 100 ms; above −70 LUFS, then above (their mean − 20 LU);
    /// the 95th minus the 10th percentile. 0 when too short or silent.
    public static func range(blocks: [Double]) -> Double {
        let windows = sliding(blocks, length: 30)
        let threshold = meanSquare(lufs: absoluteGate)
        let loud = windows.filter { $0 > threshold }
        guard !loud.isEmpty else { return 0 }
        let relative = meanSquare(lufs: lufs(meanSquare: mean(loud)) + rangeRelativeGate)
        let kept = loud.filter { $0 > relative }.map { lufs(meanSquare: $0) }.sorted()
        guard kept.count > 1 else { return 0 }
        func percentile(_ p: Double) -> Double { kept[Int((Double(kept.count - 1) * p).rounded())] }
        return percentile(0.95) - percentile(0.10)
    }

    /// Means of every run of `length` blocks, one per block from the first full one.
    static func sliding(_ blocks: [Double], length: Int) -> [Double] {
        guard blocks.count >= length else { return [] }
        var out: [Double] = []
        out.reserveCapacity(blocks.count - length + 1)
        var sum = blocks[0..<length].reduce(0, +)
        out.append(sum / Double(length))
        for i in length..<blocks.count {
            sum += blocks[i] - blocks[i - length]
            out.append(max(0, sum) / Double(length))
        }
        return out
    }

    static func mean(_ v: [Double]) -> Double { v.reduce(0, +) / Double(max(1, v.count)) }

    /// The change in dB that brings a loudness to a target (no limit on peaks).
    public static func gain(from measured: Double, to target: Double) -> Double? {
        guard measured.isFinite, target.isFinite else { return nil }
        return target - measured
    }

    /// dB to a linear gain.
    public static func linear(_ db: Double) -> Double { pow(10, db / 20) }
}

// MARK: What is reported and aimed at

/// What a measurement found. nil for values that silence leaves without a number.
public struct LoudnessReport: Hashable, Codable, Sendable {
    /// Gated integrated loudness, LUFS.
    public var integrated: Double?
    /// Loudness range, LU.
    public var loudnessRange: Double
    /// dBTP.
    public var truePeak: Double?
    /// dBFS.
    public var samplePeak: Double?
    /// Loudest 400 ms and 3 s, LUFS.
    public var maxMomentary: Double?
    public var maxShortTerm: Double?
    /// How long was measured.
    public var seconds: Double

    public init(integrated: Double?, loudnessRange: Double, truePeak: Double?, samplePeak: Double?,
                maxMomentary: Double?, maxShortTerm: Double?, seconds: Double) {
        self.integrated = integrated; self.loudnessRange = loudnessRange; self.truePeak = truePeak
        self.samplePeak = samplePeak; self.maxMomentary = maxMomentary; self.maxShortTerm = maxShortTerm
        self.seconds = seconds
    }

    public static let silent = LoudnessReport(integrated: nil, loudnessRange: 0, truePeak: nil, samplePeak: nil,
                                              maxMomentary: nil, maxShortTerm: nil, seconds: 0)

    /// The gain in dB that brings it to the target; nil for silence.
    public func gain(to target: LoudnessTarget) -> Double? {
        integrated.flatMap { Loudness.gain(from: $0, to: target.lufs) }
    }
}

/// Where loudness is aimed.
public enum LoudnessTarget: Hashable, Codable, Sendable {
    /// −14 LUFS: YouTube, Spotify, most streaming.
    case streaming
    /// −16 LUFS: podcasts, Apple Music and Apple Podcasts.
    case podcast
    /// −23 LUFS: EBU R128 broadcast.
    case broadcast
    /// Any loudness, LUFS (kept within −40…−5).
    case custom(Double)

    public static let presets: [LoudnessTarget] = [.streaming, .podcast, .broadcast]
    /// The true peak a normalised export never goes over, dBTP.
    public static let truePeakCeiling = -1.0
    public static let customRange: ClosedRange<Double> = -40 ... -5

    public var lufs: Double {
        switch self {
        case .streaming: return -14
        case .podcast: return -16
        case .broadcast: return -23
        case .custom(let v): return v.isFinite ? min(max(v, Self.customRange.lowerBound), Self.customRange.upperBound) : -14
        }
    }

    public var title: String {
        switch self {
        case .streaming: return "YouTube / Spotify (−14 LUFS)"
        case .podcast: return "Podcast / Apple (−16 LUFS)"
        case .broadcast: return "Broadcast EBU R128 (−23 LUFS)"
        case .custom: return "Custom (\(Int(lufs.rounded())) LUFS)"
        }
    }
}
