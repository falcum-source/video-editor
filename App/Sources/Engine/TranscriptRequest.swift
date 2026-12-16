import EditorCore
import Foundation

/// Capture consent and the recordings the user saw before a dialog, task hop or system permission prompt.
struct TranscriptRequest {
    let source: UUID?
    let locale: Locale
    let ids: [UUID]
    let localOnly: Bool
    private let project: Project
    private let originals: [UUID: Transcript]
    private let routes: [UUID: [Int]]

    init(source: UUID?, locale: Locale, localOnly: Bool, project: Project, files: [UUID: Transcript],
         streams: (UUID) -> [Int]?) {
        self.source = source
        self.locale = locale
        self.localOnly = localOnly
        self.project = project
        originals = files
        let requested = source.map { [$0] } ?? project.untranscribedMedia(files)
        ids = requested
        routes = Dictionary(uniqueKeysWithValues: requested.map { ($0, streams($0) ?? []) })
    }

    var replacesWords: Bool { source.flatMap { originals[$0] } != nil }

    /// Only block replacement where the recognizer flagged missing speech AND the
    /// saved transcript has words there. Music in an existing pause is harmless.
    /// Both the unresolved ranges and transcript words are in recording order.
    func missedSavedWord(_ id: UUID, gaps: [TimeRange]) -> Time? {
        guard !gaps.isEmpty, let saved = originals[id] else { return nil }
        var index = 0
        for gap in gaps {
            while index < saved.words.count {
                let word = saved.words[index]
                let middle = word.start + word.duration.scaled(by: 0.5)
                if middle >= gap.end { break }
                if gap.contains(middle) { return word.start }
                index += 1
            }
        }
        return nil
    }

    func savedStreams(_ id: UUID) -> [Int] { routes[id] ?? [] }

    func requiresDevice(_ id: UUID, currentPreference: Bool) -> Bool {
        localOnly || currentPreference || !savedStreams(id).isEmpty
    }

    func matches(_ id: UUID, in current: Project, transcript: Transcript?, streams: [Int]?) -> Bool {
        guard routes[id] != nil, current.id == project.id,
              let original = project.mediaItem(id), let item = current.mediaItem(id),
              item.fileName == original.fileName, item.kind == original.kind,
              original.audioStreams == nil || original.audioStreams == item.audioStreams,
              transcript == originals[id], (streams ?? []) == savedStreams(id) else { return false }
        // A timeline request covers only the clips present when it was made.
        return source != nil || (current.focusedSequence == project.focusedSequence && current.tracks == project.tracks)
    }
}
