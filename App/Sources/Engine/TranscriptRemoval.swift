import EditorCore
import Foundation

/// A review retains the same word indices and sequence until the user applies it.
struct TranscriptRemoval: Identifiable, Sendable {
    struct Match: Identifiable, Sendable {
        let run: ClosedRange<Int>
        let span: TimeRange
        let text: String
        let context: String
        let crossesClips: Bool
        var id: Int { run.lowerBound }
    }

    let id = UUID()
    let project: Project
    let path: [UUID]
    let files: [UUID: Transcript]
    let words: [TimelineWord]
    let selections: [ClosedRange<Int>]
    let query: String?
    let ripple: Bool

    func matches() -> [Match] {
        selections.compactMap { run in
            guard let span = project.timelineRange(of: words, run) else { return nil }
            let start = max(0, run.lowerBound - 3)
            let end = min(words.count - 1, run.upperBound + 3)
            let first = words[run.lowerBound].clipID
            let context = words[start...end].map(\.text).joined(separator: " ")
            let text = words[run].map(\.text).joined(separator: " ")
            return Match(run: run, span: span, text: text, context: context,
                         crossesClips: words[run].contains { $0.clipID != first })
        }
    }

    func isCurrent(project: Project, path: [UUID], files: [UUID: Transcript]) -> Bool {
        self.path == path && self.project == project && self.files == files
    }

    func cuts(_ matches: [Match], selected: Set<Int>) -> [TimeRange] {
        project.normalizedCuts(matches.compactMap { selected.contains($0.id) ? $0.span : nil })
    }
}

/// Separated microphone and game streams of the same recording share one source transcript.
/// Keep each occurrence once, while retaining repeated placements at other timeline positions.
enum TimelineSpeech {
    private struct Occurrence: Hashable {
        let media: UUID
        let index: Int
        let span: TimeRange
    }

    static func words(_ project: Project, files: [UUID: Transcript]) -> [TimelineWord] {
        unique(project.timelineWords(files))
    }

    static func unique(_ words: [TimelineWord]) -> [TimelineWord] {
        var seen = Set<Occurrence>()
        return words.filter { seen.insert(Occurrence(media: $0.mediaID, index: $0.index, span: $0.range)).inserted }
    }
}
