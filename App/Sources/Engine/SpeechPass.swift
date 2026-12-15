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
        words.removeAll { $0.start >= cutoff || $0.end > first.start }
        words.append(contentsOf: hypothesis)
    }
}
