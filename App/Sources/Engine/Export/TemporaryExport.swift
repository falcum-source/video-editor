import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// One private directory per direct export. Its owner is the job presented to
/// the share sheet, or the editor holding its last still or frame sequence.
/// Queued files and caller-provided destinations never belong to this object.
final class TemporaryExport: Sendable {
    static let prefix = "DirectExport-"
    let folder: URL

    init(in temporary: URL = FileManager.default.temporaryDirectory) throws {
        folder = temporary.appendingPathComponent(Self.prefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    @MainActor private var rendered: (url: URL, revision: MediaFileIdentity?)?

    /// Pin a single direct movie, soundtrack or animation at completion.
    /// Later requests must be able to open that same regular file.
    @MainActor
    func verified(_ url: URL, finishing: Bool = false) async -> MediaFileIdentity? {
        guard url.deletingLastPathComponent() == folder else { return nil }
        let revision = await Task.detached(priority: Task.currentPriority) { () -> MediaFileIdentity? in
            guard let file = MediaFileIdentity.readOnWorker(url),
                  let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            guard MediaFileIdentity.readOnWorker(handle) == file,
                  MediaFileIdentity.readOnWorker(url) == file else { return nil }
            return file
        }.value
        if finishing, rendered == nil { rendered = (url, revision) }
        guard let revision, revision.byteCount > 0,
              rendered?.url == url, rendered?.revision == revision else { return nil }
        return revision
    }

    deinit {
        // A sequence can have a thousand frames. Keep removal off the UI thread.
        let directory = folder
        let completed = rendered
        Task.detached(priority: .utility) {
            guard let completed else {
                try? FileManager.default.removeItem(at: directory)
                return
            }
            // Cancellation can arrive while the final check is suspended.
            // A replacement or another file in the folder belongs to someone else.
            if let revision = completed.revision, MediaFileIdentity.readOnWorker(completed.url) == revision {
                _ = unlink(completed.url.path)
            }
            _ = rmdir(directory.path)
        }
    }
}
