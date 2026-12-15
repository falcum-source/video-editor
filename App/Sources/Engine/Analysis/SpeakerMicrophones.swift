import EditorCore
import Foundation

/// Speaker detection works in source time. Linked timeline strips can be split,
/// merged or reused, so a recording gets one set of source streams for both passes.
enum SpeakerMicrophones {
    enum Failure: LocalizedError {
        case changed
        case savedTranscript

        var errorDescription: String? {
            switch self {
            case .changed: return "The recording or audio tracks changed. Check the microphone selection and try again."
            case .savedTranscript: return "This recording already has a transcript. Use its saved audio tracks to keep your corrections."
            }
        }
    }

    static func automatic(for item: MediaItem) -> Set<Int> {
        let voice = item.likelyVoiceStreams
        return voice.isEmpty ? Set(0..<item.audioStreamCount) : Set(voice)
    }

    /// Never pass an invalid or empty selection to the recognizer. An empty
    /// request there could otherwise result in listening to the whole file.
    static func resolve(_ item: MediaItem, trackIDs: [Int], selection: Set<Int>?,
                        hasTranscript: Bool, saved: [Int]?) throws -> [Int] {
        if hasTranscript, selection != nil { throw Failure.savedTranscript }
        let indices: [Int]
        if hasTranscript, let saved {
            guard Set(saved).count == saved.count else { throw Failure.changed }
            indices = saved.sorted()
        } else {
            indices = (selection ?? automatic(for: item)).sorted()
        }
        guard !indices.isEmpty else { throw Failure.changed }
        for index in indices {
            guard trackIDs.indices.contains(index), index < item.audioStreamCount else { throw Failure.changed }
            if let expected = item.audioStream(index)?.trackID, expected != 0, expected != trackIDs[index] {
                throw Failure.changed
            }
        }
        return indices
    }
}

extension EditorModel {
    func automaticSpeakerMicrophones(for item: MediaItem) -> Set<Int> {
        SpeakerMicrophones.automatic(for: item)
    }
}
