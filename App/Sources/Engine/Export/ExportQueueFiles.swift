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

    init(project: Project, settings: ExportSettings, folder: URL) throws {
        let resolved = try settings.resolved(for: project)
        let drawn = settings.includeCaptions ? project : project.hidingCaptions()
        ExportSources.visit(drawn, range: resolved.range, video: true, audio: resolved.audio != .none) { item, _, _, _ in
            let name = item.fileName
            guard sources[name] == nil else { return }
            // A missing original is not permission to substitute whatever appears later.
            sources[name] = Self.token(in: folder, name: name) ?? ""
        }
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

    func encode(to encoder: Encoder) throws {
        var copy = queue
        copy.format = ExportQueue.currentFormat
        try copy.encode(to: encoder)
        try Metadata(iosFiles: files).encode(to: encoder)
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
        return Self(queue: queue, files: metadata.iosFiles ?? [:])
    }

    private struct Metadata: Codable {
        var iosFiles: [UUID: ExportQueueFiles]?
    }
}
