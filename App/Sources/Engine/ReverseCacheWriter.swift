import Foundation

/// The open editor and a queued export have separate libraries but share a project's
/// reverse files. Only one of them should encode each file at a time.
actor ReverseCacheWriter {
    static let shared = ReverseCacheWriter()
    private var writing: [URL: Task<Void, Error>] = [:]

    func prepare(_ destination: URL, write: @escaping (URL) async throws -> Void) async throws {
        let key = destination.standardizedFileURL
        if let active = writing[key] { return try await active.value }
        let files = FileManager.default
        if files.fileExists(atPath: key.path) { return }

        let task = Task {
            // Never remove another writer's scratch file, even if the project folder
            // is accessed through a different path. Keep the media extension.
            let draft = key.deletingLastPathComponent()
                .appendingPathComponent("making-" + UUID().uuidString)
                .appendingPathExtension(key.pathExtension)
            defer { try? files.removeItem(at: draft) }
            try await write(draft)
            do {
                try files.moveItem(at: draft, to: key)
            } catch CocoaError.fileWriteFileExists where files.isReadableFile(atPath: key.path) {
                // A completed file was installed while this writer was finishing.
            }
        }
        writing[key] = task
        defer { writing[key] = nil }
        try await task.value
    }
}
