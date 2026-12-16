import EditorCore
import Foundation

/// Rescanning needs source positions once, even when the same recording
/// appears repeatedly, at different speeds or backwards. Keep first-use
/// ordering for anonymous ID allocation, and source order for measurement.
struct SpeakerSelection: Sendable {
    let ids: [UUID]
    let indices: [UUID: [Int]]
    let hasSpeaker: Bool

    init(project: Project, files: [UUID: Transcript]) throws {
        try Task.checkCancellation()
        var ordered: [UUID] = [], seen: [UUID: Set<Int>] = [:]
        var labelled = false
        for (i, word) in CaptionTranscript.words(project, files: files).enumerated() {
            if i.isMultiple(of: 1024) { try Task.checkCancellation() }
            if seen[word.mediaID] == nil { ordered.append(word.mediaID) }
            seen[word.mediaID, default: []].insert(word.index)
            if word.speaker != nil { labelled = true }
        }
        ids = ordered
        indices = try seen.mapValues { values in
            try Task.checkCancellation()
            return values.sorted()
        }
        hasSpeaker = labelled
    }
}
