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
    // In-memory only. A replacement in Files can keep the path and track IDs.
    let revisions: [UUID: MediaFileIdentity]

    init(source: UUID?, locale: Locale, localOnly: Bool, project: Project, files: [UUID: Transcript],
         revision: (UUID) -> MediaFileIdentity? = { _ in nil }, streams: (UUID) -> [Int]?) {
        self.source = source
        self.locale = locale
        self.localOnly = localOnly
        self.project = project
        originals = files
        let requested = source.map { [$0] } ?? project.untranscribedMedia(files)
        ids = requested
        revisions = Dictionary(uniqueKeysWithValues: requested.compactMap { id in revision(id).map { (id, $0) } })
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

    /// Quiet speech can fall below the energy threshold. A saved word well
    /// inside a new gap is independent evidence to check before overwriting.
    func quietLoss(in result: Transcript) -> Time? {
        let id = result.mediaID
        guard originals[id] != nil, let item = project.mediaItem(id) else { return nil }
        let span = TimeRange(start: .zero, duration: item.duration)
        let tolerance = Time(seconds: 0.35)
        let gaps = TranscriptCoverage.gaps(in: span, words: result.words.lazy.map(\.range)).map {
            TimeRange(start: $0.start == .zero ? .zero : $0.start + tolerance,
                      end: $0.end == span.end ? span.end : $0.end - tolerance)
        }
        return missedSavedWord(id, gaps: gaps)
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

/// A tentative replacement that dropped a previously transcribed passage. The saved
/// file stays untouched until the editor chooses the new version.
@MainActor
final class TranscriptReplacement {
    let request: TranscriptRequest
    let result: Transcript
    let streams: [Int]
    let missed: Time
    let revision: MediaFileIdentity?
    private let run: Int
    private var pending = true

    init(request: TranscriptRequest, result: Transcript, streams: [Int], missed: Time, run: Int, revision: MediaFileIdentity? = nil) {
        self.request = request
        self.result = result
        self.streams = streams
        self.missed = missed
        self.run = run
        self.revision = revision ?? request.revisions[result.mediaID]
    }

    func discard() { pending = false }

    /// Cancelled alerts and callbacks from a previous transcription must not
    /// replace anything, even if both runs started with identical words.
    func claim(currentRun: Int) -> Bool {
        defer { discard() }
        return pending && run == currentRun
    }
}

/// A successful recognition can still return only the opening and closing words.
/// Use the same four-second threshold as the retry pass, including quiet gaps
/// which did not trigger that pass. The supplied word ranges are in time order.
enum TranscriptCoverage {
    static func gaps(in span: TimeRange, words: some Sequence<TimeRange>) -> [TimeRange] {
        var cursor = span.start
        var gaps: [TimeRange] = []
        func append(until end: Time) {
            if end - cursor >= Time(seconds: 4) { gaps.append(TimeRange(start: cursor, end: end)) }
        }
        for range in words {
            if range.start >= span.end { break }
            append(until: range.start)
            cursor = max(cursor, range.end)
        }
        append(until: span.end)
        return gaps
    }
}
