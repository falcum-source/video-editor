import EditorCore
import Foundation

/// Audible clips and video with tracked redactions. The editor can relink or close a source
/// while the writer is running, so check the files the composition actually uses.
struct ExportAudioSources: Sendable {
    struct Input: Sendable {
        let loadID: UUID
        let reverseID: UUID?
        let trackIDs: [Int]
    }

    let range: TimeRange
    private(set) var inputs: [UUID: Input] = [:]
    private var files: [URL: (revision: MediaFileIdentity, name: String, picture: Bool)] = [:]

    init(range: TimeRange) { self.range = range }

    mutating func include(_ clip: Clip, item: MediaItem, source: MediaLibrary.Loaded,
                          reverse: ReversedMedia.Copy?) throws {
        guard let revision = source.fileIdentity else { throw Self.changed(item.name) }
        try record(source.asset.url, revision, item.name)
        let tracks = source.streams
        let selected = clip.audioStreams(of: tracks.count)
        if clip.reversed {
            guard let reverse, reverse.sourceRevision == revision else { throw Self.changed(item.name) }
            for index in selected {
                guard let file = reverse.audioFiles[index] else { throw Self.changed(item.name) }
                try record(file.url, file.revision, item.name)
            }
        }
        inputs[clip.id] = Input(loadID: source.loadID, reverseID: reverse?.loadID,
                                trackIDs: selected.map { Int(tracks[$0].trackID) })
    }

    /// A moving blur is tied to pictures in the original recording, even
    /// when the clip is muted or the user exports without a soundtrack.
    mutating func includeRedaction(_ clip: Clip, item: MediaItem, source: MediaLibrary.Loaded,
                                   reverse: ReversedMedia.Copy?) throws {
        guard let revision = source.fileIdentity,
              !clip.reversed || clip.freeze || reverse?.sourceRevision == revision else {
            throw Self.changed(item.name, picture: true)
        }
        try record(source.asset.url, revision, item.name, picture: true)
    }

    var pictureOnly: Self? {
        var result = Self(range: range)
        result.files = files.filter { $0.value.picture }
        return result.files.isEmpty ? nil : result
    }

    private mutating func record(_ url: URL, _ revision: MediaFileIdentity, _ name: String, picture: Bool = false) throws {
        if let prior = files[url] {
            guard prior.revision == revision else { throw Self.changed(name, picture: picture || prior.picture) }
            if picture && !prior.picture { files[url]?.picture = true }
        } else {
            files[url] = (revision, name, picture)
        }
    }

    /// Once per distinct file, off the main thread. Run before reading and
    /// again after finishing, including when a job was suspended in between.
    func verify() async throws {
        try Task.checkCancellation()
        guard !files.isEmpty else { return }
        let job = Task.detached(priority: Task.currentPriority) { [files] in
            for (url, file) in files {
                try Task.checkCancellation()
                guard MediaFileIdentity.readOnWorker(url) == file.revision else { throw Self.changed(file.name, picture: file.picture) }
            }
        }
        try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        try Task.checkCancellation()
    }

    private static func changed(_ name: String, picture: Bool = false) -> ExportError {
        if picture {
            return .failed("Couldn’t verify “\(name)” for its tracked masks. Check the original recording, reopen the project and review the masks before exporting.")
        }
        return .failed("Couldn’t verify the sound for “\(name)”. Check the original recording, reopen the project and export again.")
    }
}
