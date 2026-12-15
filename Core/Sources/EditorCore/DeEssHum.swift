import Foundation

/// Takes the edge off "s" and "sh" sounds: while the sound above `frequency` (heard through a high pass) is louder
/// than `threshold`, a high shelf at `frequency` turns that part down, three quarters of the excess and at most
/// `range` dB. The shelf is worked out again every 32 samples as the cut moves; with no cut it is left out, so
/// the sound is untouched. Never allocates after `init`.
public final class DeEsser {
    public static let step = 32
    public let sampleRate: Double
    public let channels: Int
    private var detector = BiquadSection.identity
    private var detectorMemory: [BiquadMemory]
    private var shelfMemory: [BiquadMemory]
    private var envelope: [Double]
    private var shelf = BiquadSection.identity
    private var shelfCut = 0.0
    private var frequency = 6000.0
    private var threshold = 1.0
    private var range = 1.0
    private let attack: Double, release: Double
    private var last = (Double.nan, Double.nan, Double.nan)
    /// The deepest cut in the last `process` call, dB (for tests and meters).
    public private(set) var lastReduction = 0.0

    public init(sampleRate: Double, channels: Int) {
        self.sampleRate = sampleRate
        self.channels = max(1, channels)
        detectorMemory = Array(repeating: BiquadMemory(), count: self.channels)
        shelfMemory = Array(repeating: BiquadMemory(), count: self.channels)
        envelope = Array(repeating: 0, count: self.channels)
        attack = exp(-1 / (0.0005 * sampleRate))
        release = exp(-1 / (0.06 * sampleRate))
    }

    /// frequency Hz, threshold dB (of the high band, full scale 0), range dB.
    public func set(frequency f: Double, threshold dB: Double, range r: Double) {
        guard (f, dB, r) != last else { return }
        last = (f, dB, r)
        frequency = f
        detector = .highPass(frequency: f, sampleRate: sampleRate)
        threshold = pow(10, dB / 20)
        range = max(0, r)
        shelfCut = 0
        shelf = .identity
    }

    public func reset() {
        for c in 0..<channels { detectorMemory[c] = BiquadMemory(); shelfMemory[c] = BiquadMemory(); envelope[c] = 0 }
        shelfCut = 0
        shelf = .identity
    }

    public func process(_ data: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        lastReduction = 0
        let count = min(count, channels)
        var start = 0
        while start < frames {
            let n = min(Self.step, frames - start)
            // The loudest high band of any channel over this step decides the cut (all channels alike, so the
            // stereo picture doesn't move).
            var loudest = 0.0
            for c in 0..<count {
                let x = data[c] + start
                var m = detectorMemory[c], env = envelope[c]
                for i in 0..<n {
                    let level = abs(m.run(Double(x[i]), detector))
                    env = level > env ? level + (env - level) * attack : level + (env - level) * release
                    loudest = max(loudest, env)
                }
                detectorMemory[c] = m; envelope[c] = env
            }
            let cut = loudest > threshold ? min(range, 20 * log10(loudest / threshold) * 0.75) : 0
            lastReduction = max(lastReduction, cut)
            if abs(cut - shelfCut) > 0.05 || (cut == 0 && shelfCut != 0) {
                shelfCut = cut
                shelf = cut < 0.01 ? .identity : .highShelf(frequency: frequency, gain: -cut, sampleRate: sampleRate)
            }
            for c in 0..<count {
                let x = data[c] + start
                var m = shelfMemory[c]
                if shelfCut == 0 {
                    // Untouched, but the shelf's memory follows the sound so a cut starts without a click.
                    for i in 0..<n { _ = m.run(Double(x[i]), shelf) }
                } else {
                    for i in 0..<n { x[i] = Float(m.run(Double(x[i]), shelf)) }
                }
                shelfMemory[c] = m
            }
            start += n
        }
    }
}

/// Takes out mains hum: narrow notches at `frequency` (50 or 60 Hz) and its harmonics. `amount` 0…1 blends from
/// the untouched sound to the fully notched one. Never allocates after `init`.
public final class DeHummer {
    public static let maxHarmonics = 8
    public let sampleRate: Double
    public let channels: Int
    private var sections: [BiquadSection]
    private var memory: [BiquadMemory]
    private var used = 0
    private var amount = 0.0
    private var last = (Double.nan, Double.nan)

    public init(sampleRate: Double, channels: Int) {
        self.sampleRate = sampleRate
        self.channels = max(1, channels)
        sections = Array(repeating: .identity, count: Self.maxHarmonics)
        memory = Array(repeating: BiquadMemory(), count: Self.maxHarmonics * self.channels)
    }

    /// The notches' centres: `frequency` × 1…`harmonics`, below 45 % of the sample rate.
    public static func frequencies(base: Double, harmonics: Int, sampleRate: Double) -> [Double] {
        (1...max(1, min(harmonics, maxHarmonics))).map { base * Double($0) }.filter { $0 < sampleRate * 0.45 }
    }

    public func set(frequency: Double, harmonics: Double, amount a: Double) {
        amount = min(max(a, 0), 1)
        guard (frequency, harmonics) != last else { return }
        last = (frequency, harmonics)
        let centres = Self.frequencies(base: frequency, harmonics: Int(harmonics.rounded()), sampleRate: sampleRate)
        used = centres.count
        for (k, f) in centres.enumerated() {
            // The same width (about 5 Hz) for every harmonic, so music between them stays.
            sections[k] = .notch(frequency: f, q: f / 5, sampleRate: sampleRate)
        }
    }

    public func reset() {
        for i in 0..<memory.count { memory[i] = BiquadMemory() }
    }

    public func process(_ data: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        guard used > 0 else { return }
        for c in 0..<min(count, channels) {
            let x = data[c]
            for i in 0..<frames {
                let v = Double(x[i])
                var y = v
                for k in 0..<used { y = memory[c * Self.maxHarmonics + k].run(y, sections[k]) }
                x[i] = Float(v + amount * (y - v))
            }
        }
    }
}
