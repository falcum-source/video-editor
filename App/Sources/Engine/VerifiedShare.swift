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

    /// Only run once per process, even when a second iPad scene opens. A
    /// share extension may still be reading a recent handoff after a crash.
    private static let startupSweep: Void = {
        let now = Date()
        Task.detached(priority: .utility) {
            removeAbandonedCopies(in: FileManager.default.temporaryDirectory, now: now)
        }
    }()

    static func scheduleCleanup() { _ = startupSweep }

    /// Never enumerate Documents, project storage, or Nearby's resumable
    /// Caches/Nearby-* batches. Match only our flat temporary share folders.
    static func removeAbandonedCopies(in temporary: URL, now: Date) {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: temporary.path) else { return }
        let cutoff = now.timeIntervalSince1970 - 24 * 60 * 60
        for name in names {
            let direct = name.hasPrefix(TemporaryExport.prefix)
            let prefix = direct ? TemporaryExport.prefix : "Share-"
            guard name.hasPrefix(prefix), let id = UUID(uuidString: String(name.dropFirst(prefix.count))),
                  name == prefix + id.uuidString else { continue }
            let folder = temporary.appendingPathComponent(name, isDirectory: true)
            let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            func expired(_ name: String, type: mode_t) -> Bool {
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_mode & mode_t(S_IFMT) == type else { return false }
                #if canImport(Darwin)
                let modified = info.st_mtimespec
                #else
                let modified = info.st_mtim
                #endif
                return Double(modified.tv_sec) + Double(modified.tv_nsec) / 1e9 < cutoff
            }
            guard expired(".", type: mode_t(S_IFDIR)),
                  let entries = try? manager.contentsOfDirectory(atPath: folder.path),
                  entries.count <= (direct ? 1001 : 64), // 1,000 frames and one contact sheet
                  entries.allSatisfy({ expired($0, type: mode_t(S_IFREG)) }) else { continue }
            // No recursive removal. A new entry or a directory swapped in
            // underneath us cannot redirect deletion outside the open folder.
            for entry in entries { _ = unlinkat(fd, entry, 0) }
            _ = rmdir(folder.path)
        }
    }

    /// Provider and coordinator errors may include filenames, paths and URLs.
    static func message(for error: Error) -> String {
        if let failure = error as? Failure, let message = failure.errorDescription { return message }
        if (error as? CocoaError)?.code == .fileWriteOutOfSpace || (error as? POSIXError)?.code == .ENOSPC {
            return "Free space on this device before sharing a private copy."
        }
        return "Couldn’t prepare a private copy. Check the file in Files and try again."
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

    static func copy(_ source: URL, token: String, to destination: URL, limit: Int64,
                     progress: ((Double) -> Void)? = nil, copyOnWrite: (URL, URL) -> Bool) throws -> Int64 {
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
            var lastReport = 0.0
            while left > 0 {
                try Task.checkCancellation()
                guard let data = try input.read(upToCount: Int(min(left, 1 << 20))), !data.isEmpty else {
                    throw Failure.changed
                }
                try output.write(contentsOf: data)
                left -= Int64(data.count)
                if let progress, left > 0 {
                    // Limit callbacks to about 100 per file. The caller still
                    // needs to close and verify the file before it's complete.
                    let fraction = Double(original.byteCount - left) / Double(original.byteCount)
                    if fraction >= lastReport + 0.01 {
                        progress(fraction)
                        lastReport = fraction
                    }
                }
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
