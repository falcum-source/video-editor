import EditorCore
import Foundation

extension SpeechPass {
    /// A quiet stretch before a loud closing phrase can miss the speech-band
    /// threshold, even if the original request returned the closing words.
    /// Raise only the temporary local retry copy. Never change the mix.
    static func recoveryAudio(_ samples: [Float], sampleRate: Double, firstPass: SpeechPresence,
                              onDevice: Bool) -> (samples: [Float], boosted: Bool)? {
        guard sampleRate.isFinite, sampleRate >= 8000, sampleRate <= 192000 else { return nil }
        let segment = SpeechPresence.analyze(samples, sampleRate: sampleRate)
        if firstPass.mayHaveSpeech && segment.mayHaveSpeech { return (samples, false) }
        guard onDevice, segment.seconds >= 4, !segment.isSilent, segment.loudestDB < -38,
              !segment.mayHaveSpeech else { return nil }

        // Look for both voiced and consonant-like sounds in active 20 ms
        // frames. A pulsing note or steady hiss alone is not enough.
        let frame = Int((sampleRate * 0.02).rounded())
        let threshold = segment.loudestDB - 24
        var low = 0, high = 0
        var peak: Float = 0
        var levels: [Double] = []
        for start in stride(from: 0, to: samples.count, by: frame) {
            let end = min(start + frame, samples.count)
            var energy = 0.0
            var changes = 0
            for i in start..<end {
                let x = samples[i]
                guard x.isFinite else { return nil }
                peak = max(peak, abs(x))
                energy += Double(x * x)
                if i > start, (x >= 0) != (samples[i - 1] >= 0) { changes += 1 }
            }
            guard end - start == frame else { continue }
            let level = 10 * log10(max(1e-16, energy / Double(frame)))
            levels.append(max(threshold, level))
            if level >= threshold {
                // Two zero crossings per cycle. Below 550 Hz and above 1200 Hz.
                if changes < 22 { low += 1 }
                if changes > 48 { high += 1 }
            }
        }
        guard low >= 15, high >= 2, peak > 0, !repeatingBeat(levels) else { return nil }
        let gain = min(16, 0.95 / peak)
        let boosted = samples.map { $0 * gain }
        return SpeechPresence.analyze(boosted, sampleRate: sampleRate).mayHaveSpeech ? (boosted, true) : nil
    }

    /// A drum and hi-hat can alternate low and high frequencies just like
    /// speech. Reject strong repeats of the level envelope every 0.24…1.1 s.
    private static func repeatingBeat(_ levels: [Double]) -> Bool {
        let mean = levels.reduce(0, +) / Double(levels.count)
        let envelope = levels.map { $0 - mean }
        for lag in 12...55 {
            var dot = 0.0, norm = 0.0
            for i in lag..<envelope.count {
                let a = envelope[i], b = envelope[i - lag]
                dot += a * b
                norm += a * a + b * b
            }
            if 2 * dot >= 0.8 * norm { return true }
        }
        return false
    }
}
