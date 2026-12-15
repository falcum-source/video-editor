import Foundation

// Noise reduction by short-time spectra: the sound is cut into overlapping windowed frames, each turned into its
// spectrum, every frequency turned down by how much of it is noise (a Wiener-style gain with the
// decision-directed estimate, smoothed over neighbouring frequencies, so no "musical noise" twitters), and put
// back together. Plain Swift; the app hands in Accelerate's FFT (`SpectralTransform`) for speed.

/// A real FFT of `size` points (a power of two).
public protocol SpectralTransform: AnyObject {
    var size: Int { get }
    /// `size` samples → bins 0…size/2 (`size/2 + 1` values each in `re` and `im`), unscaled (a sine of amplitude a
    /// gives a·size/2 in its bin).
    func forward(_ input: UnsafePointer<Float>, re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>)
    /// Bins 0…size/2 → `size` samples, so that `inverse(forward(x)) == x`. May overwrite `re` and `im`.
    func inverse(re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>, output: UnsafeMutablePointer<Float>)
}

/// A plain radix-2 FFT (complex, the real input in the real part). Tables made in `init`; never allocates after.
public final class RadixTwoFFT: SpectralTransform {
    public let size: Int
    private let cosines: UnsafeMutablePointer<Float>, sines: UnsafeMutablePointer<Float>
    private let reversed: UnsafeMutablePointer<Int>
    private let workRe: UnsafeMutablePointer<Float>, workIm: UnsafeMutablePointer<Float>

    /// `size` is rounded up to a power of two (at least 4).
    public init(size: Int) {
        var n = 4
        while n < size { n <<= 1 }
        self.size = n
        cosines = .allocate(capacity: n / 2); sines = .allocate(capacity: n / 2)
        for k in 0..<n / 2 {
            let a = -2 * Double.pi * Double(k) / Double(n)
            cosines[k] = Float(cos(a)); sines[k] = Float(sin(a))
        }
        reversed = .allocate(capacity: n)
        let bits = n.trailingZeroBitCount
        for i in 0..<n {
            var r = 0, v = i
            for _ in 0..<bits { r = (r << 1) | (v & 1); v >>= 1 }
            reversed[i] = r
        }
        workRe = .allocate(capacity: n); workIm = .allocate(capacity: n)
        workRe.initialize(repeating: 0, count: n); workIm.initialize(repeating: 0, count: n)
    }

    deinit {
        cosines.deallocate(); sines.deallocate(); reversed.deallocate(); workRe.deallocate(); workIm.deallocate()
    }

    /// In place on `workRe`/`workIm`; `sign` −1 forward, +1 inverse (unscaled).
    private func transform(sign: Float) {
        let n = size
        var length = 2
        while length <= n {
            let half = length / 2, step = n / length
            var start = 0
            while start < n {
                for j in 0..<half {
                    let wr = cosines[j * step], wi = sign < 0 ? sines[j * step] : -sines[j * step]
                    let a = start + j, b = a + half
                    let tr = workRe[b] * wr - workIm[b] * wi
                    let ti = workRe[b] * wi + workIm[b] * wr
                    workRe[b] = workRe[a] - tr; workIm[b] = workIm[a] - ti
                    workRe[a] += tr; workIm[a] += ti
                }
                start += length
            }
            length <<= 1
        }
    }

    public func forward(_ input: UnsafePointer<Float>, re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>) {
        for i in 0..<size { workRe[reversed[i]] = input[i]; workIm[reversed[i]] = 0 }
        transform(sign: -1)
        for k in 0...size / 2 { re[k] = workRe[k]; im[k] = workIm[k] }
    }

    public func inverse(re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>, output: UnsafeMutablePointer<Float>) {
        // The full spectrum of a real signal: the upper half mirrors the lower, conjugated.
        let n = size
        for k in 0..<n {
            let (r, i): (Float, Float) = k <= n / 2 ? (re[k], im[k]) : (re[n - k], -im[n - k])
            workRe[reversed[k]] = r; workIm[reversed[k]] = i
        }
        workIm[reversed[0]] = 0; workIm[reversed[n / 2]] = 0
        transform(sign: 1)
        let scale = 1 / Float(n)
        for i in 0..<n { output[i] = workRe[i] * scale }
    }
}

/// The frame size and window the denoiser uses at a sample rate: about 21 ms (1024 at 44.1 and 48 kHz),
/// hop a quarter of it, a square-root Hann window before and after.
public enum SpectralFrames {
    public static func size(sampleRate: Double) -> Int {
        var n = 256
        while Double(n) < sampleRate * 0.0213 { n <<= 1 }
        return n
    }

    public static func hop(size: Int) -> Int { size / 4 }

    /// Square-root periodic Hann: its square sums to 2 over frames a quarter apart.
    public static func window(size: Int) -> [Float] {
        (0..<size).map { Float(sqrt(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(size)))) }
    }
}

/// What a recording's background noise sounds like: its average power at each frequency.
public struct NoiseProfile: Hashable, Codable, Sendable {
    public var sampleRate: Double
    public var frameSize: Int
    /// Mean power of each bin 0…frameSize/2 of the windowed frames.
    public var power: [Float]

    public init(sampleRate: Double, frameSize: Int, power: [Float]) {
        self.sampleRate = sampleRate; self.frameSize = frameSize; self.power = power
    }

    /// Learns from sound (one channel, or a mix down). With `range` (sample indices): every frame inside it, for a
    /// stretch the user marked as noise only. Without: the quietest `quietest` of the frames (10 %), leaving out
    /// digital silence. nil when there is no sound to learn from.
    public static func learn(from samples: [Float], sampleRate: Double, range: Range<Int>? = nil,
                             quietest: Double = 0.1, transform: SpectralTransform? = nil) -> NoiseProfile? {
        let n = SpectralFrames.size(sampleRate: sampleRate), hop = SpectralFrames.hop(size: n)
        let lower = max(0, range?.lowerBound ?? 0), upper = min(samples.count, range?.upperBound ?? samples.count)
        guard upper - lower >= n else { return nil }
        let window = SpectralFrames.window(size: n)
        var starts: [Int] = []
        var start = lower
        while start + n <= upper { starts.append(start); start += hop }
        // Frame energies, to pick the quietest.
        if range == nil {
            let energies: [(Int, Double)] = starts.compactMap { s in
                var e = 0.0
                for i in 0..<n { let v = Double(samples[s + i] * window[i]); e += v * v }
                return e > 1e-12 * Double(n) ? (s, e) : nil
            }
            guard !energies.isEmpty else { return nil }
            let keep = max(1, Int((Double(energies.count) * min(max(quietest, 0.01), 1)).rounded()))
            starts = energies.sorted { $0.1 < $1.1 }.prefix(keep).map(\.0)
        }
        let fft = transform ?? RadixTwoFFT(size: n)
        guard fft.size == n else { return nil }
        var sum = [Double](repeating: 0, count: n / 2 + 1)
        var frame = [Float](repeating: 0, count: n)
        var re = [Float](repeating: 0, count: n / 2 + 1), im = re
        for s in starts {
            for i in 0..<n { frame[i] = samples[s + i] * window[i] }
            frame.withUnsafeBufferPointer { f in
                re.withUnsafeMutableBufferPointer { r in
                    im.withUnsafeMutableBufferPointer { m in fft.forward(f.baseAddress!, re: r.baseAddress!, im: m.baseAddress!) }
                }
            }
            for k in 0...n / 2 { sum[k] += Double(re[k] * re[k] + im[k] * im[k]) }
        }
        let count = Double(max(1, starts.count))
        return NoiseProfile(sampleRate: sampleRate, frameSize: n, power: sum.map { Float($0 / count) })
    }

    /// The profile for another frame size or sample rate: the power at each new bin's frequency, scaled for the
    /// frame length (a frame twice as long has twice the noise power per bin).
    public func power(frameSize n: Int, sampleRate rate: Double) -> [Float] {
        if n == frameSize, rate == sampleRate { return power }
        let bins = n / 2 + 1
        guard power.count > 1, frameSize > 0, sampleRate > 0 else { return Array(repeating: 0, count: bins) }
        let scale = Float(n) / Float(frameSize)
        let step = sampleRate / Double(frameSize)
        return (0..<bins).map { k in
            let f = Double(k) * rate / Double(n)
            let x = min(f / step, Double(power.count - 1))
            let i = Int(x), t = Float(x - Double(i))
            let j = min(i + 1, power.count - 1)
            return (power[i] * (1 - t) + power[j] * t) * scale
        }
    }

    /// Whether it holds usable numbers.
    public var isSound: Bool {
        sampleRate > 0 && frameSize >= 4 && frameSize & (frameSize - 1) == 0 && power.count == frameSize / 2 + 1
            && power.allSatisfy { $0.isFinite && $0 >= 0 }
    }
}

/// Spectral noise reduction for up to `channels` channels, in real time: everything is made in `init`, and
/// `process` never allocates or locks. The sound comes out `latency` samples late (one frame, about 21 ms).
public final class SpectralDenoiser {
    public let sampleRate: Double
    public let channels: Int
    public let frameSize: Int
    public let hop: Int
    public let bins: Int
    public var latency: Int { frameSize }

    /// 0…1: how far the noise is taken down (0 changes nothing; 1 takes it down by up to `maxReduction` dB).
    public var amount: Double = 0.6
    /// dB at `amount` 1.
    public static let maxReduction = 30.0
    /// 0…1: a light de-reverb in the same pass (0, the default, leaves the denoiser exactly as it was). A room's
    /// late sound is taken to be each frequency's power of `reverbDelay` seconds ago, died away as a room of
    /// `reverbTime` would; that share of the power now is taken off (spectral subtraction), at most
    /// `maxReverbReduction` dB. A tail that dies away like the room loses it all; a steady sound only the
    /// decayed share (about 6 dB down, so −2.6 dB at 1); an onset, which nothing before it explains, nothing.
    public var dereverb: Double = 0
    /// Seconds (RT60) the room is taken to die away over; how far back its late sound starts.
    public static let reverbTime = 0.5
    public static let reverbDelay = 0.05
    public static let maxReverbReduction = 12.0
    /// How far the followed noise floor (the lows of the smoothed power) sits under the noise's mean power.
    public static let trackedBias: Float = 2

    private let fft: SpectralTransform
    private let window: UnsafeMutablePointer<Float>
    /// Per channel: the last frame of input, the overlap-add of output, and what is ready to go out.
    private let input: UnsafeMutablePointer<Float>
    private let output: UnsafeMutablePointer<Float>
    private let ready: UnsafeMutablePointer<Float>
    /// Per channel and bin: last frame's power and gain (for the decision-directed estimate), the smoothed power
    /// and the noise found by following its lows (when no profile is given).
    private let lastPower: UnsafeMutablePointer<Float>
    private let lastGain: UnsafeMutablePointer<Float>
    private let smoothed: UnsafeMutablePointer<Float>
    private let tracked: UnsafeMutablePointer<Float>
    /// Per channel: the last `reverbFrames` frames' power (two frames averaged), a ring at `historyAt`; and the
    /// share of power a room keeps over that many frames.
    private let history: UnsafeMutablePointer<Float>
    private let historyAt: UnsafeMutablePointer<Int>
    private let reverbFrames: Int
    private let reverbShare: Float
    private let reverbGains: UnsafeMutablePointer<Float>
    /// The learned profile at this frame size, or all −1 for none.
    private let profile: UnsafeMutablePointer<Float>
    private var hasProfile = false
    /// Per channel: frames still to come before the input holds a whole frame of sound (after the start or a
    /// reset); the noise floor isn't followed meanwhile, as the silence before the start would pull it down.
    private let warming: UnsafeMutablePointer<Int>
    private var filled = 0
    private let frame: UnsafeMutablePointer<Float>
    private let re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>
    private let gains: UnsafeMutablePointer<Float>
    /// How fast the followed noise floor may rise, per frame (about 3 dB a second).
    private let rise: Float

    public init(sampleRate: Double, channels: Int, transform: SpectralTransform? = nil) {
        self.sampleRate = sampleRate
        self.channels = max(1, channels)
        let n = SpectralFrames.size(sampleRate: sampleRate)
        let fft = transform.flatMap { $0.size == n ? $0 : nil } ?? RadixTwoFFT(size: n)
        self.fft = fft
        frameSize = n
        hop = SpectralFrames.hop(size: n)
        bins = n / 2 + 1
        func buffer(_ count: Int, _ value: Float = 0) -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: count)
            p.initialize(repeating: value, count: count)
            return p
        }
        window = buffer(n)
        for (i, w) in SpectralFrames.window(size: n).enumerated() { window[i] = w }
        let c = self.channels
        input = buffer(n * c); output = buffer(n * c); ready = buffer(hop * c)
        lastPower = buffer(bins * c); lastGain = buffer(bins * c, 1)
        smoothed = buffer(bins * c); tracked = buffer(bins * c, -1)
        reverbFrames = max(1, Int((Self.reverbDelay * sampleRate / Double(n / 4)).rounded()))
        history = buffer(bins * reverbFrames * c)
        historyAt = .allocate(capacity: c); historyAt.initialize(repeating: 0, count: c)
        reverbShare = Float(pow(10, -6 * Double(reverbFrames * (n / 4)) / sampleRate / Self.reverbTime))
        reverbGains = buffer(bins, 1)
        profile = buffer(bins, -1)
        frame = buffer(n); re = buffer(bins); im = buffer(bins); gains = buffer(bins)
        rise = Float(pow(10, 0.3 * Double(n / 4) / sampleRate))
        warming = .allocate(capacity: self.channels)
        warming.initialize(repeating: frameSize / hop, count: self.channels)
    }

    deinit {
        [window, input, output, ready, lastPower, lastGain, smoothed, tracked, profile, frame, re, im, gains, history,
         reverbGains].forEach { $0.deallocate() }
        warming.deallocate(); historyAt.deallocate()
    }

    /// Uses a learned profile (nil: follow the noise floor by itself). Off the audio thread.
    public func setProfile(_ noise: NoiseProfile?) {
        guard let noise, noise.isSound else {
            hasProfile = false
            profile.update(repeating: -1, count: bins)
            return
        }
        let p = noise.power(frameSize: frameSize, sampleRate: sampleRate)
        for k in 0..<bins { profile[k] = k < p.count ? p[k] : 0 }
        hasProfile = true
    }

    /// Forgets the sound inside (after a seek). The followed noise floor is kept: it is about the recording.
    public func reset() {
        input.update(repeating: 0, count: frameSize * channels)
        output.update(repeating: 0, count: frameSize * channels)
        ready.update(repeating: 0, count: hop * channels)
        lastPower.update(repeating: 0, count: bins * channels)
        lastGain.update(repeating: 1, count: bins * channels)
        history.update(repeating: 0, count: bins * reverbFrames * channels)
        warming.update(repeating: frameSize / hop, count: channels)
        filled = 0
    }

    /// Processes `frames` samples of `count` channels in place (the output `latency` samples late).
    public func process(_ channelData: UnsafePointer<UnsafeMutablePointer<Float>>, count: Int, frames: Int) {
        let count = min(count, channels)
        var i = 0
        while i < frames {
            let n = min(frames - i, hop - filled)
            for c in 0..<count {
                let x = channelData[c] + i
                let into = input + c * frameSize + (frameSize - hop) + filled
                let out = ready + c * hop + filled
                for j in 0..<n {
                    into[j] = x[j]
                    x[j] = out[j]
                }
            }
            filled += n
            i += n
            if filled == hop {
                for c in 0..<count { runFrame(channel: c) }
                filled = 0
            }
        }
    }

    /// Arrays, for tests: one channel processed with the delay taken out (same length).
    public func processWhole(_ mono: [Float]) -> [Float] {
        var data = mono + [Float](repeating: 0, count: latency)
        let pointers = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: 1)
        defer { pointers.deallocate() }
        data.withUnsafeMutableBufferPointer { b in
            pointers[0] = b.baseAddress!
            process(pointers, count: 1, frames: b.count)
        }
        return Array(data[latency...])
    }

    private func runFrame(channel c: Int) {
        let n = frameSize
        let inBuf = input + c * n, outBuf = output + c * n
        for i in 0..<n { frame[i] = inBuf[i] * window[i] }
        fft.forward(frame, re: re, im: im)

        let base = c * bins
        let floorGain = Float(pow(10, -min(max(amount, 0), 1) * Self.maxReduction / 20))
        // Taking out more than the noise's own level at higher amounts keeps the leftovers quieter.
        let over = Float(1 + min(max(amount, 0), 1))
        if warming[c] > 0 { warming[c] -= 1 }
        let following = warming[c] == 0
        // The first whole frame starts the smoothed power afresh.
        let first = following && tracked[base] < 0
        // The room's late sound, from the power `reverbFrames` frames ago (always kept, so turning it up later
        // starts with what was there).
        let room = Float(min(max(dereverb, 0), 1))
        let past = history + (c * reverbFrames + historyAt[c]) * bins
        historyAt[c] = historyAt[c] + 1 == reverbFrames ? 0 : historyAt[c] + 1
        if room > 0 {
            let floor = Float(pow(10, -Double(room) * Self.maxReverbReduction / 20))
            for k in 0..<bins {
                let p = 0.5 * (re[k] * re[k] + im[k] * im[k] + lastPower[base + k])
                let late = room * reverbShare * past[k]
                reverbGains[k] = p > 1e-20 ? max(1 - late / p, floor) : 1
            }
        }
        for k in 0..<bins {
            let p = re[k] * re[k] + im[k] * im[k]
            past[k] = 0.5 * (p + lastPower[base + k])
            // The noise floor followed through the quiet moments: down at once, up slowly.
            if following {
                let s = first ? p : smoothed[base + k] * 0.92 + p * 0.08
                smoothed[base + k] = s
                let t = tracked[base + k]
                tracked[base + k] = t < 0 || s < t ? s : t * rise
            }
            // The lows of a smoothed power sit under its mean: `trackedBias` brings them back up to it.
            let noise = max((hasProfile ? profile[k] : tracked[base + k] * Self.trackedBias) * over, 1e-20)
            let posterior = p / noise
            let prior = 0.98 * lastGain[base + k] * lastGain[base + k] * lastPower[base + k] / noise
                + 0.02 * max(posterior - 1, 0)
            gains[k] = prior / (1 + prior)
            lastPower[base + k] = p
        }
        // Smoothed across neighbouring frequencies: lone bins popping up and down are what twitters.
        var previous = gains[0]
        for k in 0..<bins {
            let next = k + 1 < bins ? gains[k + 1] : gains[k]
            let g = 0.25 * previous + 0.5 * gains[k] + 0.25 * next
            previous = gains[k]
            lastGain[base + k] = gains[k]
            var applied = max(g, floorGain)
            if room > 0 {
                // Smoothed across neighbouring frequencies too.
                let a = reverbGains[k > 0 ? k - 1 : k], b = reverbGains[k + 1 < bins ? k + 1 : k]
                applied *= 0.25 * a + 0.5 * reverbGains[k] + 0.25 * b
            }
            re[k] *= applied; im[k] *= applied
        }
        fft.inverse(re: re, im: im, output: frame)

        // Overlap-add (Hann squared sums to 2 at a quarter hop), then the oldest hop is ready.
        for i in 0..<n { outBuf[i] += frame[i] * window[i] * 0.5 }
        let r = ready + c * hop
        for i in 0..<hop { r[i] = outBuf[i] }
        // Moved down by a hop, front to back (the two stretches overlap).
        for i in 0..<(n - hop) { outBuf[i] = outBuf[i + hop]; inBuf[i] = inBuf[i + hop] }
        (outBuf + n - hop).update(repeating: 0, count: hop)
    }
}
