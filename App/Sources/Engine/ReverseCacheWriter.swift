import Foundation

/// The open editor and a queued export have separate libraries but share a project's
/// reverse files. Only one of them should encode each file at a time.
actor ReverseCacheWriter {
    static let shared = ReverseCacheWriter()
    private var writing: [URL: Task<Void, Error>] = [:]

    func prepare(_ destination: URL, valid: ((URL) -> Bool)? = nil,
                 write: @escaping (URL) async throws -> Void) async throws {
        let key = destination.standardizedFileURL
        if let active = writing[key] { return try await active.value }
        let files = FileManager.default
        let damaged: MediaFileIdentity?
        if files.fileExists(atPath: key.path) {
            guard let valid else { return }
            guard let file = MediaFileIdentity.readOnWorker(key) else { throw CocoaError(.fileReadUnknown) }
            if valid(key) { return }
            damaged = file
        } else {
            damaged = nil
        }

        let task = Task {
            // Never remove another writer's scratch file, even if the project folder
            // is accessed through a different path. Keep the media extension.
            let draft = key.deletingLastPathComponent()
                .appendingPathComponent("making-" + UUID().uuidString)
                .appendingPathExtension(key.pathExtension)
            defer { try? files.removeItem(at: draft) }
            try await write(draft)
            guard valid?(draft) != false else { throw CocoaError(.fileReadCorruptFile) }
            // Replace a truncated cache entry only after a complete retry.
            // Never remove a different stream or a newer writer's result.
            if let damaged, MediaFileIdentity.readOnWorker(key) == damaged {
                guard rename(draft.path, key.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
                return
            }
            do {
                try files.moveItem(at: draft, to: key)
            } catch CocoaError.fileWriteFileExists where files.isReadableFile(atPath: key.path) && valid?(key) != false {
                // A completed file was installed while this writer was finishing.
            }
        }
        writing[key] = task
        defer { writing[key] = nil }
        try await task.value
    }
}
