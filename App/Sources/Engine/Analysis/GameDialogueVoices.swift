import EditorCore
import Foundation

/// Anonymous labels for the timeline mix or explicitly selected timeline tracks.
/// Analyze only the audio already heard by the recognizer. No media is reopened,
/// and this never stores a name or writes back to a recording's transcript.
struct GameDialogueVoices {
    private static let minimum = Time(seconds: 0.12)
    private var readings: [TimeRange: SpeakerReading] = [:]

    /// Each recognition chunk has its own clock and may overlap its neighbors.
    /// Retain only measurements, never PCM. Decide membership after stitching
    /// so the same occurrence in two recognition chunks cannot count twice.
    mutating func observe(_ words: [TranscribedWord], samples: [Float], sampleRate: Double,
                          offset: Time) throws {
        guard sampleRate == 16_000 else { return }
        for word in words {
            try Task.checkCancellation()
            guard word.start >= .zero, word.duration >= Self.minimum,
                  word.duration <= Time(seconds: 12) else { continue }
            let key = TimeRange(start: offset + word.start, duration: word.duration)
            guard readings[key] == nil else { continue }
            let lo = Int((word.start.seconds * sampleRate).rounded())
            let hi = Int((word.end.seconds * sampleRate).rounded())
            guard lo < hi, hi <= samples.count else { continue }
            // The existing pitch and overlap analysis uses a 48 kHz clock.
            // Interpolate only this word from the 16 kHz mono speech buffer.
            var pcm: [Float] = []
            pcm.reserveCapacity((hi - lo) * 3)
            for i in lo..<hi {
                let x = samples[i], step = (samples[min(i + 1, hi - 1)] - x) / 3
                pcm.append(x)
                pcm.append(x + step)
                pcm.append(x + 2 * step)
            }
            readings[key] = SpeakerReading.measure(pcm[...])
        }
    }

    func assigning(_ words: [TranscribedWord]) throws -> [TranscribedWord] {
        var indices: [Int] = []
        var observed: [(reading: SpeakerReading, speaker: Int?)] = []
        // After stitching, competing words can still cover the same samples.
        // Never let the first token claim a voice when a full measurement
        // window is shared. Track the furthest end in timeline order so a
        // shorter nested word cannot hide a later conflict.
        var shared = [Bool](repeating: false, count: words.count)
        var longest: Int?
        for (i, word) in words.enumerated() where word.duration >= Self.minimum {
            try Task.checkCancellation()
            if let j = longest, words[j].end - word.start >= Self.minimum {
                shared[j] = true
                shared[i] = true
            }
            if longest.map({ words[$0].end < word.end }) ?? true { longest = i }
        }
        for (i, word) in words.enumerated() {
            try Task.checkCancellation()
            let key = TimeRange(start: word.start, duration: word.duration)
            guard word.speaker == nil, !shared[i], let reading = readings[key] else { continue }
            observed.append((reading, nil))
            indices.append(i)
        }
        guard !observed.isEmpty else { return words }
        let labels = SpeakerReading.labels(observed, reserved: Set(words.compactMap(\.speaker)))
        try Task.checkCancellation()
        var result = words
        for (i, label) in zip(indices, labels) { result[i].speaker = label }
        return result
    }
}
