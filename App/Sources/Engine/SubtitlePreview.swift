import EditorCore
import Foundation

/// Only a rendered preview is retained by the sheet. Audio, transcript words
/// and editor objects are never read by the worker through a mutable reference.
struct SubtitlePreview: Sendable {
    let text: String
    let names: [Int: String]
    let hasCues: Bool
    private let anonymous: String
    private let aliasesOnly: String
    private let aliases: DialogueSpeakerNames?
    private let folder: URL
    private let track: UUID?
    private let revisions: Revisions?

    // The alias sidecar is limited to 64 KiB. Large transcript files are
    // decoded once on the worker. Recheck their identities at disclosure,
    // including additions, removals and same-size atomic replacements.
    func checkedText() -> String { checked().text }

    /// Once a conflict is observed, do not resurrect the discarded names
    /// even if another window later restores the original sidecar.
    func checked() -> Self {
        guard let track, let aliases,
              let live = try? DialogueSpeakerNames(folder: folder, sequence: nil, track: track),
              live.values == aliases.values else {
            return Self(text: anonymous, names: [:], hasCues: hasCues, anonymous: anonymous, aliasesOnly: anonymous,
                        aliases: nil, folder: folder, track: nil, revisions: nil)
        }
        guard let revisions, revisions.isCurrent else {
            return Self(text: aliasesOnly, names: aliases.values, hasCues: hasCues, anonymous: anonymous,
                        aliasesOnly: aliasesOnly, aliases: aliases, folder: folder, track: track, revisions: nil)
        }
        return self
    }

    private struct Revisions: Sendable {
        let folder: URL
        let files: [String: MediaFileIdentity]

        let reviews: [UUID: SpeakerReviewReceipt]

        init?(_ folder: URL, reviews: [UUID: SpeakerReviewReceipt]) {
            guard reviews.values.allSatisfy(\.current), let urls = try? TranscriptStore.captionFiles(in: folder) else { return nil }
            var files: [String: MediaFileIdentity] = [:]
            for url in urls.values {
                guard let stamp = MediaFileIdentity.readOnWorker(url) else { return nil }
                files[url.lastPathComponent] = stamp
            }
            self.folder = folder
            self.files = files
            self.reviews = reviews
        }

        var isCurrent: Bool { Revisions(folder, reviews: reviews)?.files == files }
    }

    struct Request: Sendable {
        let project: Project
        let folder: URL
        let sources: TranscriptStore.CaptionSources
        let format: SubtitleFormat
        let track: UUID?
        let keepStyling: Bool
        let range: ExportRange
        let speakerVoices: Bool

        func prepare() async throws -> SubtitlePreview {
            try Task.checkCancellation()
            let task = Task.detached(priority: .userInitiated) { try render() }
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            try Task.checkCancellation()
            return result
        }

        func render(reviewedNames: [Int: String]? = nil) throws -> SubtitlePreview {
            try Task.checkCancellation()
            let id = track ?? CaptionExport.selection(in: project.captionTracks, explicit: nil)?.id
            var numbers = [Int: String](), local = [Int: String](), names = [Int: String]()
            var aliases: DialogueSpeakerNames?
            var revisions: Revisions?
            if format == .webVTT && speakerVoices {
                for i in 0..<64 { numbers[i] = "Speaker \(i + 1)" }
                local = numbers
                if let id, let saved = try? DialogueSpeakerNames(folder: folder, sequence: nil, track: id) {
                    aliases = saved
                    local.merge(saved.values) { _, chosen in chosen }
                    revisions = Revisions(sources.folder, reviews: sources.reviews)
                    if revisions != nil {
                        names = sources.names(in: project, track: id, range: range).mapValues {
                            $0.components(separatedBy: .newlines).joined(separator: " ")
                        }
                    }
                    names.merge(saved.values) { _, chosen in chosen }
                }
                for i in 0..<64 {
                    if names[i] == nil { names[i] = numbers[i] }
                    if let reviewedNames, reviewedNames[i] != names[i] {
                        names[i] = numbers[i]
                        local[i] = numbers[i]
                    }
                }
            }

            func output(_ labels: [Int: String]) throws -> (String, Bool) {
                try Task.checkCancellation()
                let options = SubtitleOptions(trackID: track, keepStyling: keepStyling, range: range, speakerNames: labels)
                let cues = CaptionExport.cues(in: project, options: options)
                try Task.checkCancellation()
                return (SubtitleWriter.text(cues, format: format), !cues.isEmpty)
            }
            let (text, hasCues) = try output(names)
            // Pre-render safe fallbacks so even an edit during a long render
            // never forces a fresh subtitle pass on the UI thread.
            let aliasesOnly = local == names ? text : try output(local).0
            let anonymous = local == numbers ? aliasesOnly : try output(numbers).0
            try Task.checkCancellation()
            return SubtitlePreview(text: text, names: names, hasCues: hasCues, anonymous: anonymous,
                                   aliasesOnly: aliasesOnly, aliases: aliases, folder: folder, track: id, revisions: revisions)
        }
    }
}
