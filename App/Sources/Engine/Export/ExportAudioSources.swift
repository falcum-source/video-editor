import EditorCore
import Foundation

/// Only the clips heard in this export. The editor can relink or close a source
/// while the writer is running, so check the files the composition actually uses.
struct ExportAudioSources: Sendable {
    struct Input: Sendable {
        let loadID: UUID
        let reverseID: UUID?
        let trackIDs: [Int]
    }

    let range: TimeRange
    private(set) var inputs: [UUID: Input] = [:]
    private var files: [URL: (revision: MediaFileIdentity, name: String)] = [:]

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
                guard reverse.audioFiles.indices.contains(index) else { throw Self.changed(item.name) }
                let file = reverse.audioFiles[index]
                try record(file.url, file.revision, item.name)
            }
        }
        inputs[clip.id] = Input(loadID: source.loadID, reverseID: reverse?.loadID,
                                trackIDs: selected.map { Int(tracks[$0].trackID) })
    }

    private mutating func record(_ url: URL, _ revision: MediaFileIdentity, _ name: String) throws {
        if let prior = files[url] {
            guard prior.revision == revision else { throw Self.changed(name) }
        } else {
            files[url] = (revision, name)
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
                guard MediaFileIdentity.readOnWorker(url) == file.revision else { throw Self.changed(file.name) }
            }
        }
        try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
        try Task.checkCancellation()
    }

    private static func changed(_ name: String) -> ExportError {
        .failed("Couldn’t verify the sound for “\(name)”. Check the original recording, reopen the project and export again.")
    }
}
