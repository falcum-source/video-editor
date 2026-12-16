import EditorCore
import Foundation

/// New recognition only. Never reinterpret a saved transcript, manual speaker
/// decision or an explicit track selection as an automatic choice.
enum GameDialogueSpeech {
    /// A recording can have a silent mic alongside dialogue on the game track.
    /// Keep each active mic, falling back to the other tracks only if necessary.
    /// Returning the original route for complete silence allows the recognizer's
    /// usual no-sound handling instead of treating [] as "all tracks".
    static func selection(count: Int, preferred: [Int], active: (Int) throws -> Bool) rethrows -> [Int] {
        let selected = try preferred.filter(active)
        if !selected.isEmpty { return selected }
        let initial = Set(preferred)
        let fallback = try (0..<count).filter { !initial.contains($0) }.filter(active)
        return fallback.isEmpty ? preferred : fallback
    }

    /// One 20 ms frame with sound at the mixdown's silence floor is enough.
    /// Do not require a second of speech or dismiss short exclamations.
    static func audible(_ samples: [Float], sampleRate: Double) -> Bool {
        guard sampleRate.isFinite, sampleRate > 0, sampleRate <= 384_000 else { return false }
        let frame = max(1, Int((sampleRate * 0.02).rounded()))
        for start in stride(from: 0, to: samples.count, by: frame) {
            let end = min(start + frame, samples.count)
            var energy = 0.0
            for i in start..<end where samples[i].isFinite {
                let value = Double(samples[i])
                energy += value * value
            }
            if energy >= Double(end - start) * 1e-6 { return true }
        }
        return false
    }

    /// Recognition and recovery both use chunk-local times. Check these before
    /// stitching chunks, while the original PCM is already in memory. Confidence
    /// zero is Apple's "unknown". Never reject a word solely for missing a score.
    static func filter(_ words: [TranscribedWord], samples: [Float], sampleRate: Double) -> [TranscribedWord] {
        guard !words.isEmpty, !samples.isEmpty, sampleRate.isFinite,
              (8_000...192_000).contains(sampleRate) else { return [] }
        let frame = Int((0.01 * sampleRate).rounded())
        var sound = IndexSet()
        for start in stride(from: 0, to: samples.count, by: frame) {
            let end = min(start + frame, samples.count)
            var energy = 0.0
            for i in start..<end where samples[i].isFinite {
                let x = Double(samples[i])
                energy += x * x
            }
            // Below the mixdown floor to retain quiet words recovered with gain.
            if energy > Double(end - start) * 1e-8 { sound.insert(start / frame) }
        }
        guard !sound.isEmpty else { return [] }
        return words.enumerated().compactMap { index, word in
            var result = word
            let start = max(0, Int((word.start.seconds * sampleRate).rounded(.down)))
            let end = min(samples.count, start + max(frame, Int((word.duration.seconds * sampleRate).rounded(.up))))
            guard start < end else { return nil }
            let firstFrame = start / frame, lastFrame = (end - 1) / frame
            // A short tolerance covers timestamp quantization and words reported
            // without duration. Never borrow a distant line across a silent gap.
            let margin = lastFrame - firstFrame <= 3 ? 3 : 0
            guard let first = sound.integerGreaterThanOrEqualTo(max(0, firstFrame - margin)),
                  first <= lastFrame + margin else { return nil }
            if word.confidence > 0 && word.confidence < 0.05 {
                let lo = max(0, start - 3 * frame), hi = min(samples.count, end + 3 * frame)
                let audio = samples[lo..<hi]
                let peak = audio.reduce(Float.zero) { max($0, abs($1)) }
                guard peak.isFinite, peak > 0 else { return nil }
                let normalized = audio.map { $0 / peak }
                guard SpeechPresence.analyze(normalized, sampleRate: sampleRate).activeSeconds > 0 else { return nil }
            }
            if first > firstFrame + 3, first <= lastFrame {
                let onset = Time(seconds: Double(first * frame) / sampleRate)
                let duration = word.duration - (onset - word.start)
                if duration > .zero, index + 1 == words.count || onset < words[index + 1].start {
                    result.start = onset
                    result.duration = duration
                }
            }
            return result
        }
    }
}
