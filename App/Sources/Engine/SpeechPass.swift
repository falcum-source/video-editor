import EditorCore
import Foundation

/// A recognizer can revise its current phrase or start over after a pause. A new
/// hypothesis replaces the overlapping suffix, never a disjoint earlier phrase.
/// Only used within one audio file. The serial recognizer queue owns this state.
struct SpeechPass {
    static func chunks(for duration: Time) -> [TranscriptionChunk] {
        Project.transcriptionChunks(duration: duration, maxLength: Time(seconds: 15), overlap: Time(seconds: 2))
    }

    private(set) var words: [TranscribedWord] = []

    mutating func receive(_ hypothesis: [TranscribedWord]) {
        guard let first = hypothesis.first else { return }
        // A small timestamp revision of the first word is not a new utterance.
        let cutoff = first.start - Time(seconds: 0.25)
        words.removeAll {
            $0.end > first.start || $0.start >= first.start ||
            ($0.start >= cutoff && Self.token($0) == Self.token(first))
        }
        words.append(contentsOf: hypothesis)
    }

    private static func token(_ word: TranscribedWord) -> String {
        word.text.lowercased().trimmingCharacters(in: .punctuationCharacters)
    }

    /// Retain words heard on only one side of an overlap. Two recognitions can
    /// place the same word on opposite sides of the nominal ownership boundary.
    static func join(_ pieces: [(chunk: TranscriptionChunk, words: [TranscribedWord])]) -> [TranscribedWord] {
        var result: [TranscribedWord] = []
        let jitter = Time(seconds: 0.15)
        for (chunk, local) in pieces {
            var tail = result.count
            while tail > 0 && result[tail - 1].end >= chunk.range.start - jitter { tail -= 1 }
            let previous = result.count
            var consumed = Set<Int>()
            for var word in local {
                word.start += chunk.range.start
                let middle = word.start + word.duration.scaled(by: 0.5)
                let match = (tail..<previous).first { i in
                    guard !consumed.contains(i) else { return false }
                    let old = result[i]
                    let overlap = min(word.end, old.end) - max(word.start, old.start)
                    let shorter = min(old.duration, word.duration)
                    if overlap > shorter.scaled(by: 0.5) { return true }
                    return abs((old.start - word.start).flicks) <= jitter.flicks && token(old) == token(word)
                }
                if let match {
                    consumed.insert(match)
                    if chunk.owned.contains(middle) { result[match] = word }
                } else {
                    result.append(word)
                }
            }
            if tail < previous { result[tail...].sort { $0.start < $1.start } }
        }
        return result
    }
}
