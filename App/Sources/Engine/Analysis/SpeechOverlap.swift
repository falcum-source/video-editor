import Foundation

/// A veto for already voiced, single-microphone words. Look for two simultaneous low pitches
/// that move independently of the harmonics of a single voice. Never assign a speaker here.
enum SpeechOverlap {
    // Keep the quiet microphone pitch search and overlap veto at the same
    // −60 dBFS RMS floor. The Hann window retains 3/8 of the power.
    static let quietMicMeanSquare = 1e-6
    private static let quietMicPower = quietMicMeanSquare * Double(n) * 3 / 8

    // At 6 kHz a Hann window spans 85 ms, separating peaks about 30 Hz apart.
    private static let n = 512
    private static let hz = 6000.0 / Double(n)
    private static let window = (0..<n).map { 0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(n)) }
    private static let cosine = (0..<n/2).map { cos(2 * .pi * Double($0) / Double(n)) }
    private static let sine = (0..<n/2).map { sin(2 * .pi * Double($0) / Double(n)) }
    private static let order = (0..<n).map { index -> Int in
        var reversed = 0, value = index
        for _ in 0..<n.trailingZeroBitCount { reversed = reversed * 2 + value % 2; value /= 2 }
        return reversed
    }

    private struct Pair {
        let low: Double
        let high: Double

        func matches(_ other: Pair) -> Bool {
            abs(low - other.low) <= 0.06 * low && abs(high - other.high) <= 0.06 * high
        }
    }

    /// One digital click can be much louder than both voices. Compare the
    /// highest peak to the third highest 1 ms block, allowing a short click
    /// to straddle a block boundary. Keep the usual gate unless that difference
    /// exceeds 12 dB. No extra buffer, even for a long recognition segment.
    private static func peaks(_ pcm: ArraySlice<Float>) -> (maximum: Float, sustained: Float) {
        var first: Float = 0, second: Float = 0, third: Float = 0
        for start in stride(from: pcm.startIndex, to: pcm.endIndex, by: 48) {
            var peak: Float = 0
            for i in start..<min(pcm.endIndex, start + 48) { peak = max(peak, abs(pcm[i])) }
            if peak >= first {
                third = second
                second = first
                first = peak
            } else if peak >= second {
                third = second
                second = peak
            } else if peak > third {
                third = peak
            }
        }
        return (first, first.isFinite && first > 4 * third ? third : first)
    }

    static func likely(_ pcm: ArraySlice<Float>, quietMic: Bool = false) -> Bool {
        guard pcm.count >= 5760 else { return false }
        var real = [Double](repeating: 0, count: n)
        var imaginary = real
        let (maximum, sustained) = peaks(pcm)
        let floor = quietMic ? quietMicPower : 0.002
        let ordinaryGate = max(floor, Double(maximum) * Double(maximum) * 1.8)
        let sustainedGate = max(floor, Double(sustained) * Double(sustained) * 1.8)
        var previous: [Pair] = []
        let last = pcm.endIndex - n * 8
        // At most 24 frames per word, including its beginning and end.
        let steps = min(23, max(1, (last - pcm.startIndex) / 1440))
        for step in 0...steps {
            let start = pcm.startIndex + (last - pcm.startIndex) * step / steps
            var power = 0.0
            for i in 0..<n {
                let j = start + i * 8
                var sample = 0.0
                for k in j..<(j + 8) { sample += Double(pcm[k]) }
                sample = sample * window[i] / 8
                power += sample * sample
                real[order[i]] = sample
                imaginary[i] = 0
            }
            // Never relax the gate for a frame containing the transient.
            // Its broadband energy could itself look like competing pitches.
            guard power.isFinite, power > sustainedGate,
                  power > ordinaryGate || !pcm[start..<(start + n * 8)].contains(where: { abs($0) > sustained })
            else { previous = []; continue }
            spectrum(&real, &imaginary)
            let current = pairs(real)
            if current.contains(where: { pair in previous.contains(where: pair.matches) }) { return true }
            previous = current
        }
        return false
    }

    /// In-place radix-2 transform with the input already in bit-reversed order.
    private static func spectrum(_ real: inout [Double], _ imaginary: inout [Double]) {
        var half = 1
        while half < n {
            let step = n / (2 * half)
            for block in stride(from: 0, to: n, by: 2 * half) {
                for j in 0..<half {
                    let i = block + j, k = i + half
                    let c = cosine[j * step], s = sine[j * step]
                    let a = real[k] * c - imaginary[k] * s
                    let b = real[k] * s + imaginary[k] * c
                    real[k] = real[i] - a
                    imaginary[k] = imaginary[i] - b
                    real[i] += a
                    imaginary[i] += b
                }
            }
            half *= 2
        }
        for i in 0...90 { real[i] = real[i] * real[i] + imaginary[i] * imaginary[i] }
    }

    private static func pairs(_ power: [Double]) -> [Pair] {
        let top = power[6...89].max() ?? 0
        guard top > 0 else { return [] }
        var peaks: [(frequency: Double, energy: Double)] = []
        for i in 6...89 where power[i] > 0.012 * top && power[i] > power[i - 1] && power[i] >= power[i + 1] {
            let a = power[i - 1], b = power[i], c = power[i + 1]
            let offset = 0.5 * (a - c) / (a - 2 * b + c)
            peaks.append(((Double(i) + offset) * hz, b))
        }
        var out: [Pair] = []
        for (index, low) in peaks.enumerated() where low.frequency <= 330 {
            for high in peaks.dropFirst(index + 1) where high.frequency <= 380 {
                let f = low.frequency, g = high.frequency
                guard g - f > 27, abs(g - (g / f).rounded() * f) > max(10, g * 0.045) else { continue }
                if peaks.prefix(index).contains(where: {
                    abs(g - (g / $0.frequency).rounded() * $0.frequency) < 12 ||
                    abs(f - (f / $0.frequency).rounded() * $0.frequency) < 12
                }) { continue }
                let weaker = min(low.energy, high.energy)
                guard weaker > top * 0.035 else { continue }
                func supported(_ pitch: Double, other: Double) -> Bool {
                    peaks.contains {
                        let x = $0.frequency
                        return x > pitch * 1.8 && abs(x - (x / pitch).rounded() * pitch) < 11
                            && abs(x - (x / other).rounded() * other) > 16
                    }
                }
                // Two tones without overtones also qualify. With complex speech, require an
                // independent overtone of each pitch to avoid counting a single voice twice.
                guard peaks.count == 2 || (supported(g, other: f) && supported(f, other: g)) else { continue }
                out.append(Pair(low: f, high: g))
            }
        }
        return out
    }
}
