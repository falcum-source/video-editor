import EditorCore
import Foundation

/// A queue snapshot freezes edit decisions, but Files can replace a local recording
/// or published movie without changing its path, size or audio track numbers.
struct ExportQueueFiles: Codable {
    private var sources: [String: String] = [:]
    var published: String?

    /// Durable only between the final render and the queue's completion save.
    /// Older rows have no such intent, even if they still carry an output name.
    struct Publication: Codable {
        let name: String
        let token: String
    }
    var publishing: Publication?

    /// When queued from the editor, bind the same media the user reviewed.
    /// A background editor opens them again and cannot see an earlier replacement.
    /// A different, unopened project has no live revisions to compare.
    init(project: Project, settings: ExportSettings, folder: URL,
         openedRevision: ((MediaItem) -> MediaFileIdentity?)? = nil) throws {
        let resolved = try settings.resolved(for: project)
        let drawn = settings.includeCaptions ? project : project.hidingCaptions()
        var checked = Set<UUID>()
        try ExportSources.visit(drawn, range: resolved.range, video: true, audio: resolved.audio != .none) { item, _, _, _ in
            guard checked.insert(item.id).inserted else { return }
            let name = item.fileName
            // Read once per file, but verify every alias against its own opened revision.
            // Never re-read to bind a newer revision after checking the earlier one.
            let token = sources[name] ?? Self.token(in: folder, name: name) ?? ""
            if let openedRevision {
                guard let revision = openedRevision(item), revision.renderToken == token else {
                    throw ExportError.failed("Couldn’t verify “\(name)” against the open project. Check the original media, reopen the project and review your edits before queuing again.")
                }
            }
            // A missing original is not permission to substitute whatever appears later.
            sources[name] = token
        }
    }

    func checkReviews(_ reviews: RecordingReviews, project: Project, settings: ExportSettings) throws {
        let output = try settings.resolved(for: project)
        let drawn = settings.includeCaptions ? project : project.hidingCaptions()
        let required = RecordingReviews.required(drawn, range: output.range, video: true, audio: output.audio != .none)
        try reviews.require(required) { sources[$0.name] }
    }

    func problem(in folder: URL) -> String? {
        for (name, saved) in sources {
            guard !saved.isEmpty, Self.token(in: folder, name: name) == saved else {
                return "“\(name)” changed or couldn’t be verified. Check the original media and queue a new export."
            }
        }
        return nil
    }

    private static func token(in folder: URL, name: String) -> String? {
        guard !name.isEmpty, name != ".", name != "..", !name.unicodeScalars.contains("/"),
              !name.unicodeScalars.contains("\0") else { return nil }
        return MediaFileIdentity.readOnWorker(folder.appendingPathComponent(name))?.renderToken
    }
}

/// Add one optional local field to the same atomic queue file. The shared decoder
/// still owns version checks, and existing queue files need no migration step.
struct ExportQueueArchive: Encodable {
    var queue: ExportQueue
    var files: [UUID: ExportQueueFiles]

    /// A cancelled writer may still own a large partial when its row is
    /// removed. Keep only the local work slot, never a path supplied by Files.
    struct Work: Codable {
        let id: UUID
        let type: ExportFileType

        init(_ item: ExportQueueItem) {
            id = item.id
            type = item.settings.effectiveFileType
        }

        var name: String { id.uuidString + "." + type.fileExtension }
    }
    var removedWork: Work? = nil
    var pauseReason: String? = nil

    func encode(to encoder: Encoder) throws {
        var copy = queue
        copy.format = ExportQueue.currentFormat
        try copy.encode(to: encoder)
        try Metadata(iosFiles: files, iosRemovedWork: removedWork, iosPauseReason: pauseReason).encode(to: encoder)
    }

    func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    static func decode(_ data: Data) throws -> Self {
        let queue = try ExportQueue.decode(data)
        let metadata = try JSONDecoder().decode(Metadata.self, from: data)
        return Self(queue: queue, files: metadata.iosFiles ?? [:], removedWork: metadata.iosRemovedWork,
                    pauseReason: metadata.iosPauseReason)
    }

    private struct Metadata: Codable {
        var iosFiles: [UUID: ExportQueueFiles]?
        var iosRemovedWork: Work?
        var iosPauseReason: String?
    }
}
