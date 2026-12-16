import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A URL in Files can point to different bytes by the time a share
/// extension opens it. Keep the version recorded by the publishing job.
struct PublishedFile: Sendable {
    let url: URL
    let token: String
}

/// Create a private, immutable handoff only on request. Keep it alive through
/// the activity's completion, independently of the lifetime of the source row.
final class VerifiedShare: Identifiable, Sendable {
    let urls: [URL]
    private let folder: URL

    private init(urls: [URL], folder: URL) {
        self.urls = urls
        self.folder = folder
    }

    deinit {
        let directory = folder
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: directory) }
    }

    enum Failure: LocalizedError {
        case changed, needsFiles
        var errorDescription: String? {
            switch self {
            case .changed: return "A file changed or moved. Check the original in Files before sharing."
            case .needsFiles: return "A private copy would use too much space. Check the file and share it directly from Files."
            }
        }
    }

    // A regular copy API can silently fall back to duplicating an entire
    // recording. Ask explicitly for copy-on-write and cap any fallback.
    static func clone(_ source: URL, _ target: URL) -> Bool {
        #if canImport(Darwin)
        return clonefile(source.path, target.path, UInt32(CLONE_NOFOLLOW)) == 0
        #else
        return false
        #endif
    }

    static func prepare(_ files: [PublishedFile],
                        copyOnWrite: @escaping (URL, URL) -> Bool = clone) async throws -> VerifiedShare {
        try Task.checkCancellation()
        guard !files.isEmpty else { throw Failure.changed }
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("Share-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            var available: Int64 = 64 << 20
            var copies = [URL]()
            for file in files {
                try Task.checkCancellation()
                let destination = folder.appendingPathComponent(file.url.lastPathComponent, isDirectory: false)
                let limit = available
                let used = try await ArchiveFileAccess.withFile(at: file.url, mode: .read) { source in
                    try copy(source, token: file.token, to: destination, limit: limit, copyOnWrite: copyOnWrite)
                }
                available -= used
                copies.append(destination)
            }
            try Task.checkCancellation()
            return VerifiedShare(urls: copies, folder: folder)
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
    }

    private static func copy(_ source: URL, token: String, to destination: URL, limit: Int64,
                             copyOnWrite: (URL, URL) -> Bool) throws -> Int64 {
        guard let original = MediaFileIdentity.readOnWorker(source), original.renderToken == token else {
            throw Failure.changed
        }
        let cloned = copyOnWrite(source, destination)
        if !cloned {
            guard original.byteCount <= limit else { throw Failure.needsFiles }
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            guard MediaFileIdentity.readOnWorker(input) == original else { throw Failure.changed }
            let fd = open(destination.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var left = original.byteCount
            while left > 0 {
                try Task.checkCancellation()
                guard let data = try input.read(upToCount: Int(min(left, 1 << 20))), !data.isEmpty else {
                    throw Failure.changed
                }
                try output.write(contentsOf: data)
                left -= Int64(data.count)
            }
            try output.close()
        }
        try Task.checkCancellation()
        guard MediaFileIdentity.readOnWorker(source) == original,
              MediaFileIdentity.readOnWorker(destination)?.byteCount == original.byteCount else {
            throw Failure.changed
        }
        return cloned ? 0 : original.byteCount
    }
}
