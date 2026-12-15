import Foundation

/// A look-ahead limiter that keeps the true peak (BS.1770's 4× oversampled peak) under a ceiling, for the end of
/// an export. The sound comes out `latency` frames late; `flush` gives the last of it.
///
/// How: every frame's needed gain (ceiling ÷ its true peak, at most 1) goes through a sliding minimum a little
/// longer than the look-ahead, then a smooth release, then a moving average as long as the look-ahead. The
/// average of minimums that all include a peak is at most the gain that peak needs, so the gain is already down
/// when the peak comes out, and it moves in a ramp instead of a step. Samples are also hard-limited to the ceiling
/// as a last guard. Never allocates after `init`.
public final class TruePeakLimiter {
    public let channels: Int
    public let sampleRate: Double
    /// The ceiling, linear.
    public let ceiling: Double
    /// Frames the sound comes out late.
    public let latency: Int

    private let lookahead: Int
    private let window: Int
    private let releaseCoefficient: Double
    private let detector: TruePeakDetector
    /// The delayed sound, `latency` frames of every channel, a ring.
    private let delay: UnsafeMutablePointer<Float>
    private var delayPosition = 0
    /// The sliding minimum: a ring of (frame number, needed gain), rising from front to back.
    private let minFrames: UnsafeMutablePointer<Int>
    private let minGains: UnsafeMutablePointer<Double>
    private var minFront = 0, minCount = 0
    /// The moving average of the smoothed gain.
    private let average: UnsafeMutablePointer<Double>
    private var averagePosition = 0
    private var averageSum: Double
    private var envelope = 1.0
    private var frame = 0
    /// The smallest gain used so far (for reports), linear.
    public private(set) var deepestGain = 1.0

    /// - ceiling: dBTP (−1 by default). lookahead: seconds (5 ms). release: seconds to come back about 63 %.
    public init(sampleRate: Double, channels: Int, ceiling: Double = LoudnessTarget.truePeakCeiling,
                lookahead seconds: Double = 0.005, release: Double = 0.1) {
        self.channels = max(1, channels)
        self.sampleRate = sampleRate
        // A tenth of a dB below what was asked: the interpolated peaks between gain steps are estimates.
        self.ceiling = pow(10, (ceiling - 0.1) / 20)
        let ahead = max(1, Int(seconds * sampleRate))
        lookahead = ahead
        window = ahead + 8
        latency = ahead + 6
        releaseCoefficient = exp(-1 / max(1, release * sampleRate))
        detector = TruePeakDetector(channels: self.channels)
        delay = .allocate(capacity: latency * self.channels)
        delay.initialize(repeating: 0, count: latency * self.channels)
        minFrames = .allocate(capacity: window + 1)
        minFrames.initialize(repeating: 0, count: window + 1)
        minGains = .allocate(capacity: window + 1)
        minGains.initialize(repeating: 1, count: window + 1)
        average = .allocate(capacity: ahead)
        average.initialize(repeating: 1, count: ahead)
        averageSum = Double(ahead)
    }

    deinit {
        delay.deallocate(); minFrames.deallocate(); minGains.deallocate(); average.deallocate()
    }

    public func reset() {
        detector.reset()
        delay.update(repeating: 0, count: latency * channels)
        delayPosition = 0
        minFront = 0; minCount = 0
        average.update(repeating: 1, count: lookahead)
        averagePosition = 0
        averageSum = Double(lookahead)
        envelope = 1
        frame = 0
        deepestGain = 1
    }

    /// Processes interleaved frames in place, after multiplying them by `gain`. The output is the input of
    /// `latency` frames before (silence at first).
    public func process(interleaved samples: UnsafeMutablePointer<Float>, frames count: Int, gain: Float = 1) {
        for f in 0..<count { step(samples + f * channels, gain: gain) }
    }

    /// The last `latency` frames still inside, as interleaved samples (call once at the end).
    public func flush(into out: UnsafeMutablePointer<Float>) {
        out.update(repeating: 0, count: latency * channels)
        process(interleaved: out, frames: latency, gain: 1)
    }

    /// Arrays, for tests and small jobs: the processed input with the delay taken out (same length).
    public func processWhole(_ interleaved: [Float], gain: Float = 1) -> [Float] {
        var data = interleaved
        data.withUnsafeMutableBufferPointer { b in
            if let base = b.baseAddress { process(interleaved: base, frames: b.count / channels, gain: gain) }
        }
        var tail = [Float](repeating: 0, count: latency * channels)
        tail.withUnsafeMutableBufferPointer { flush(into: $0.baseAddress!) }
        let all = data + tail
        return Array(all[(latency * channels)...])
    }

    @inline(__always)
    private func step(_ x: UnsafeMutablePointer<Float>, gain: Float) {
        // How far this frame must come down.
        var peak = 0.0
        for c in 0..<channels {
            let v = x[c] * gain
            x[c] = v
            peak = max(peak, detector.push(v, channel: c), abs(Double(v)))
        }
        detector.advance()
        let needed = peak > ceiling ? ceiling / peak : 1

        // Sliding minimum over the last `window` frames.
        while minCount > 0, minGains[(minFront + minCount - 1) % (window + 1)] >= needed { minCount -= 1 }
        let back = (minFront + minCount) % (window + 1)
        minFrames[back] = frame; minGains[back] = needed
        minCount += 1
        while minFrames[minFront] <= frame - window { minFront = (minFront + 1) % (window + 1); minCount -= 1 }
        let held = minGains[minFront]

        // Down at once, back up slowly.
        envelope = held < envelope ? held : held + (envelope - held) * releaseCoefficient
        averageSum += envelope - average[averagePosition]
        average[averagePosition] = envelope
        averagePosition = (averagePosition + 1) % lookahead
        let g = min(1, averageSum / Double(lookahead))
        deepestGain = min(deepestGain, g)
        frame += 1

        // Out goes the frame from `latency` ago, at the gain worked out for it.
        let slot = delay + delayPosition * channels
        let limit = Float(ceiling)
        for c in 0..<channels {
            let out = slot[c] * Float(g)
            slot[c] = x[c]
            x[c] = min(max(out, -limit), limit)
        }
        delayPosition = (delayPosition + 1) % latency
    }
}
