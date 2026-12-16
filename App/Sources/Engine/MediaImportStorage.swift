import Darwin
import Foundation

/// Keep incomplete copies off the project's durable Media path. Files providers
/// grant a coordinated read, while picker representations expire in their callback.
enum MediaImportStorage {
    struct Changed: LocalizedError {
        var errorDescription: String? { "The file changed or is unavailable. Check the original and try again." }
    }

    /// Pin readable originals before earlier files hold up the batch. A
    /// provider placeholder has no stable bytes until the coordinated read.
    static func selectedRevision(_ url: URL) -> MediaFileIdentity? {
        guard url.isFileURL, !Task.isCancelled else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let revision = MediaFileIdentity.readOnWorker(url),
              (try? CloudArchives.state(of: url, requireCloud: false)) == .current else { return nil }
        return revision
    }

    static func selections(_ urls: [URL]) async -> [MediaFileIdentity?] {
        let work = Task.detached(priority: .userInitiated) {
            var revisions: [MediaFileIdentity?] = []
            for url in urls {
                if Task.isCancelled { break }
                revisions.append(selectedRevision(url))
            }
            return revisions
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    /// Called synchronously inside temporary provider callbacks. The destination
    /// belongs to a private scratch directory that the caller cleans up on error.
    static func copy(_ source: URL, to target: URL, expected: MediaFileIdentity? = nil,
                     progress: (@Sendable (Double) -> Void)? = nil,
                     clone: (URL, URL) -> Bool = VerifiedShare.clone) throws {
        try Task.checkCancellation()
        var file = source
        if (try? source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
            // An alias supplied next to the actual media can be materialized.
            // Never follow a provider link out of its folder into app storage.
            file = source.resolvingSymlinksInPath()
            guard file.deletingLastPathComponent().path == source.deletingLastPathComponent().resolvingSymlinksInPath().path
            else { throw Changed() }
        }
        guard let revision = MediaFileIdentity.readOnWorker(file), expected == nil || expected == revision else { throw Changed() }
        do {
            // Prefer an APFS clone. Otherwise copy in cancellable 1 MiB chunks.
            _ = try VerifiedShare.copy(file, token: revision.renderToken, to: target,
                                       limit: .max, progress: progress, copyOnWrite: clone)
        } catch is VerifiedShare.Failure {
            throw Changed()
        } catch let error as POSIXError where error.code == .ENOSPC {
            throw CocoaError(.fileWriteOutOfSpace)
        }
    }

    static func coordinatedCopy(_ source: URL, to target: URL, expected: MediaFileIdentity? = nil,
                                progress: (@Sendable (Double) -> Void)? = nil) async throws {
        try await ArchiveFileAccess.withFile(at: source, mode: .read) { readable in
            // An offline provider can expose the old bytes during a sync.
            guard try CloudArchives.state(of: readable, requireCloud: false) == .current else { throw Changed() }
            try copy(readable, to: target, expected: expected, progress: progress)
            guard try CloudArchives.state(of: readable, requireCloud: false) == .current else { throw Changed() }
        }
    }

    /// Only app-owned temporary files can be moved. Publish by a single
    /// exclusive rename on the project volume, never by copying over a file.
    static func install(_ source: URL, at target: URL, moving: Bool, expected: MediaFileIdentity? = nil,
                        progress: (@Sendable (Double) -> Void)? = nil) async throws -> MediaFileIdentity {
        try Task.checkCancellation()
        let manager = FileManager.default
        let folder = target.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        var scratch: URL?
        defer { if let scratch { try? manager.removeItem(at: scratch) } }
        let staged: URL
        if moving {
            staged = source
        } else {
            let work = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                       appropriateFor: folder, create: true)
            scratch = work
            staged = work.appendingPathComponent(target.lastPathComponent, isDirectory: false)
            try await coordinatedCopy(source, to: staged, expected: expected, progress: progress)
        }
        try Task.checkCancellation()
        guard let before = MediaFileIdentity.readOnWorker(staged),
              !moving || expected == nil || expected == before else { throw Changed() }
        guard renamex_np(staged.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == ENOSPC { throw CocoaError(.fileWriteOutOfSpace) }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        guard let installed = MediaFileIdentity.readOnWorker(target), before.matchesAfterRename(installed) else {
            throw Changed()
        }
        return installed
    }
}
