import EditorCore
import Foundation

extension SpeechPass {
    /// Screen an unrecognised interval for local review or retry. Only a
    /// quiet on-device retry can change the level of the temporary copy.
    static func recoveryAudio(_ samples: [Float], sampleRate: Double, firstPass: SpeechPresence,
                              onDevice: Bool, finalReply: Bool = false) -> (samples: [Float], boosted: Bool, shortReply: Bool)? {
        guard sampleRate.isFinite, sampleRate >= 8000, sampleRate <= 192000 else { return nil }
        let segment = SpeechPresence.analyze(samples, sampleRate: sampleRate)
        if firstPass.mayHaveSpeech && segment.mayHaveSpeech { return (samples, false, false) }
        guard sampleRate == 16_000, segment.seconds <= 6, !segment.isSilent, !segment.mayHaveSpeech else { return nil }
        // Removing the recognised closing word can leave a reply with
        // slightly less than a second of active sound. Require a speech-like
        // first pass AND varied pitch and consonants inside the reply itself.
        let shortReply = finalReply && firstPass.mayHaveSpeech && segment.seconds >= 2 &&
            segment.loudestDB >= -38 && segment.speechLikeSeconds >= shortReplyMinimum
        guard shortReply || (onDevice && segment.seconds >= 4 && segment.loudestDB < -38) else { return nil }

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
        guard low >= 15, high >= 2, peak > 0, !repeatingBeat(levels),
              hasVoicedVariation(samples, loudestDB: segment.loudestDB, shortReply: shortReply) else { return nil }
        if shortReply { return (samples, false, true) }
        let gain = min(16, 0.95 / peak)
        let boosted = samples.map { $0 * gain }
        return SpeechPresence.analyze(boosted, sampleRate: sampleRate).mayHaveSpeech ? (boosted, true, false) : nil
    }

    /// A changing fan or ringing keystrokes can pass the level and crossing
    /// checks. Look for several voiced periods in the 16 kHz mono retry audio.
    private static func hasVoicedVariation(_ samples: [Float], loudestDB: Double, shortReply: Bool) -> Bool {
        let threshold = 640 * pow(10.0, (loudestDB - 20) / 10)
        var frame = [Float](repeating: 0, count: 160)
        var histogram = [Int](repeating: 0, count: 51)
        var voiced = 0
        // The last reply can be barely a second long. Sample its pitch
        // every 10 ms so moving a cut by half a frame doesn't decide it.
        let density = shortReply ? 4 : 1
        for start in stride(from: 0, through: samples.count - 640, by: 640 / density) {
            if Task.isCancelled { return false }
            // Average down to 4 kHz. Reuse one 40 ms buffer across the clip.
            var energy = 0.0
            for j in frame.indices {
                let i = start + j * 4
                var sum: Float = 0
                for k in i..<(i + 4) {
                    let x = samples[k]
                    energy += Double(x * x)
                    sum += x
                }
                frame[j] = sum * 0.25
            }
            guard energy > threshold else { continue }
            let mean = frame.reduce(0, +) / Float(frame.count)
            for j in frame.indices { frame[j] -= mean }
            // First strong repetition in the 80–400 Hz range. Counting all
            // multiples would mistake a single ringing tone for varying pitch.
            for lag in 10...50 {
                var dot: Float = 0, norm: Float = 0
                for j in lag..<frame.count {
                    let a = frame[j], b = frame[j - lag]
                    dot += a * b
                    norm += a * a + b * b
                }
                if 2 * dot > 0.7 * norm {
                    histogram[lag] += 1
                    voiced += 1
                    break
                }
            }
        }
        // At least 480 ms voiced, including 320 ms outside a single pitch band.
        guard voiced >= 12 * density else { return false }
        return (11...49).allSatisfy { lag in
            voiced - histogram[lag - 1] - histogram[lag] - histogram[lag + 1] >= 8 * density
        }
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
