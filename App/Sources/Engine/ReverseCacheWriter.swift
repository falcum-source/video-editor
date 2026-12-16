import Foundation

/// Open editors and queued exports share one writer per destination. Only one
/// video pass can hold a frame batch at once. Audio can still proceed separately.
actor ReverseCacheWriter {
    static let shared = ReverseCacheWriter()

    private final class Job {
        let write: (URL) async throws -> Void
        let valid: ((URL) async -> Bool)?
        var clients: [UUID: CheckedContinuation<Void, Error>] = [:]
        var task: Task<Void, Never>?

        init(valid: ((URL) async -> Bool)?, write: @escaping (URL) async throws -> Void) {
            self.valid = valid
            self.write = write
        }
    }

    private var writing: [URL: Job] = [:]
    private var videoBusy = false
    private var waiting: [URL] = []

    func prepare(_ destination: URL, valid: ((URL) async -> Bool)? = nil,
                 write: @escaping (URL) async throws -> Void) async throws {
        try Task.checkCancellation()
        let key = destination.standardizedFileURL
        // A completed picture never waits behind an unrelated long encode.
        if writing[key] == nil, let existing = MediaFileIdentity.readOnWorker(key),
           await valid?(key) != false, MediaFileIdentity.readOnWorker(key) == existing {
            try Task.checkCancellation()
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (client: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else { client.resume(throwing: CancellationError()); return }
                if let active = writing[key] {
                    active.clients[id] = client
                    return
                }
                let job = Job(valid: valid, write: write)
                job.clients[id] = client
                writing[key] = job
                if key.pathExtension == "mov" {
                    waiting.append(key)
                    startNextVideo()
                } else {
                    start(key, job: job, video: false)
                }
            }
        } onCancel: {
            Task { await self.cancel(id, key: key) }
        }
        try Task.checkCancellation()
    }

    #if DEBUG
    func clientCount(_ url: URL) -> Int { writing[url.standardizedFileURL]?.clients.count ?? 0 }
    #endif

    private func cancel(_ id: UUID, key: URL) {
        guard let job = writing[key], let client = job.clients.removeValue(forKey: id) else { return }
        client.resume(throwing: CancellationError())
        guard job.clients.isEmpty else { return }
        writing[key] = nil
        waiting.removeAll { $0 == key }
        // A reopened project can enqueue a new job immediately. The next
        // video still waits for the cancelled writer to release its buffers.
        job.task?.cancel()
    }

    private func startNextVideo() {
        guard !videoBusy, !waiting.isEmpty else { return }
        let key = waiting.removeFirst()
        guard let job = writing[key] else { return }
        videoBusy = true
        start(key, job: job, video: true)
    }

    private func start(_ key: URL, job: Job, video: Bool) {
        job.task = Task {
            let result: Result<Void, Error>
            do {
                try Task.checkCancellation()
                try await publish(key, job: job)
                result = .success(())
            } catch {
                result = .failure(error)
            }
            if writing[key] === job { writing[key] = nil }
            for client in job.clients.values { client.resume(with: result) }
            if video {
                videoBusy = false
                startNextVideo()
            }
        }
    }

    private func publish(_ key: URL, job: Job) async throws {
        let files = FileManager.default
        let damaged: MediaFileIdentity?
        if files.fileExists(atPath: key.path) {
            guard let valid = job.valid else { return }
            guard let file = MediaFileIdentity.readOnWorker(key) else { throw CocoaError(.fileReadUnknown) }
            if await valid(key), MediaFileIdentity.readOnWorker(key) == file { return }
            try Task.checkCancellation()
            damaged = file
        } else {
            damaged = nil
        }
        let draft = key.deletingLastPathComponent()
            .appendingPathComponent("making-" + UUID().uuidString)
            .appendingPathExtension(key.pathExtension)
        defer { try? files.removeItem(at: draft) }
        try await job.write(draft)
        try Task.checkCancellation()
        guard await job.valid?(draft) != false else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        // Never remove a different stream or another writer's newer result.
        if let damaged, MediaFileIdentity.readOnWorker(key) == damaged {
            guard rename(draft.path, key.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            return
        }
        do {
            try files.moveItem(at: draft, to: key)
        } catch CocoaError.fileWriteFileExists {
            guard files.isReadableFile(atPath: key.path), await job.valid?(key) != false else {
                throw CocoaError(.fileWriteFileExists)
            }
            // A completed file was installed while this writer was finishing.
        }
    }
}
