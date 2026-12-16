import Darwin
import EditorCore
import Foundation

/// A "Destinova Studio" folder in the user's iCloud Drive, for project archives (never live projects: a project
/// folder being edited and synced at the same time would fight). Works only once the app has the iCloud Documents
/// capability (docs/effects-and-keyframes.md, "Project archives, versions and recovery", says what the owner turns
/// on); until then `folder()` is nil and nothing here does anything.
enum CloudArchives {
    /// An archive in the iCloud folder.
    struct Item: Identifiable, Hashable {
        var id: URL { url }
        /// Where it is (or will be, once downloaded).
        let url: URL
        let name: String
        /// False while only iCloud has it: `download` fetches it.
        let isDownloaded: Bool
        let byteCount: Int64?
        let modified: Date?
    }

    enum Failure: LocalizedError {
        case unavailable, downloadTimedOut, alreadyExists, conflict, notCurrent, publicationChanged

        var errorDescription: String? {
            switch self {
            case .unavailable: return "iCloud Drive isn't available. Check that you're signed in to iCloud and iCloud Drive is on."
            case .downloadTimedOut: return "The file couldn't be downloaded from iCloud. Try again with a better connection."
            case .conflict: return "This archive has conflicting versions. Resolve them in Files before opening it."
            case .publicationChanged: return "The archive moved or changed while saving. Check iCloud Drive in Files before trying again."
            case .notCurrent: return "The latest archive isn’t downloaded. Check iCloud Drive and try again."
            case .alreadyExists: return "An archive with this name already exists in iCloud Drive. Save a copy with another name in Files."
            }
        }
    }

    /// `<container>/Documents`, which iCloud Drive shows as "Destinova Studio" (NSUbiquitousContainers in the
    /// Info.plist). nil without the entitlement, or when the user is signed out of iCloud or iCloud Drive is off.
    /// The first call can take a while: never on the main thread.
    static func folder() async -> URL? {
        await Task.detached(priority: .utility) { () -> URL? in
            // nil: the first container in the app's entitlements.
            guard let container = FileManager.default.url(forUbiquityContainerIdentifier: nil) else { return nil }
            let documents = container.appendingPathComponent("Documents", isDirectory: true)
            try? FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
            return documents
        }.value
    }

    static var isAvailable: Bool { FileManager.default.ubiquityIdentityToken != nil }

    /// Copy an already prepared archive without consuming the file being shared.
    static func save(_ archive: URL) async throws -> URL {
        guard let folder = await folder() else { throw Failure.unavailable }
        return try await save(archive, in: folder)
    }

    static func save(_ archive: URL, in folder: URL) async throws -> URL {
        let scratch = try stagingFolder(for: folder, name: archive.lastPathComponent)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let staged = scratch.appendingPathComponent(archive.lastPathComponent)
        guard let source = MediaFileIdentity.readOnWorker(archive) else { throw ArchiveFailure.archiveChanged }
        _ = try VerifiedShare.copy(archive, token: source.renderToken, to: staged,
                                   limit: .max, copyOnWrite: VerifiedShare.clone)
        return try await publish(staged, in: folder).url
    }

    static func save(_ project: Project, from source: URL, in folder: URL, options: ArchiveOptions,
                     progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> ArchiveExport {
        // The Files picker may still be sharing its own temporary archive in another window.
        let name = ProjectArchive.fileName(for: project.name)
        let scratch = try stagingFolder(for: folder, name: name)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let staged = scratch.appendingPathComponent(name)
        let made = try await ProjectArchiver.export(project, from: source, to: staged, options: options, progress: progress)
        let saved = try await publish(made.url, in: folder)
        return ArchiveExport(url: saved.url, manifest: made.manifest, notes: made.notes, publishedToken: saved.token)
    }

    private static func stagingFolder(for folder: URL, name: String) throws -> URL {
        try Task.checkCancellation()
        // Avoid packing gigabytes or initiating an iCloud download for a known duplicate.
        try checkName(folder.appendingPathComponent(name, isDirectory: false))
        // A private directory on the destination volume allows a single rename even for large archives.
        return try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                           appropriateFor: folder, create: true)
    }

    private static func checkName(_ target: URL) throws {
        // An evicted archive may have only its hidden iCloud placeholder on this device.
        let placeholder = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).icloud")
        if FileManager.default.fileExists(atPath: target.path) || FileManager.default.fileExists(atPath: placeholder.path) {
            throw Failure.alreadyExists
        }
    }

    private static func publish(_ staged: URL, in folder: URL) async throws -> (url: URL, token: String) {
        try Task.checkCancellation()
        let target = folder.appendingPathComponent(staged.lastPathComponent, isDirectory: false)
        return try await ArchiveFileAccess.withFile(at: target, mode: .publish) { url in
            try checkName(url)
            try Task.checkCancellation()
            // Capture the file we moved, even if a later sync reuses the path.
            let handle = try FileHandle(forReadingFrom: staged)
            defer { try? handle.close() }
            guard let before = MediaFileIdentity.readOnWorker(handle),
                  MediaFileIdentity.readOnWorker(staged) == before else { throw ArchiveFailure.archiveChanged }
            // A competing writer can arrive after a file-exists check. Let the filesystem arbitrate.
            guard renamex_np(staged.path, url.path, UInt32(RENAME_EXCL)) == 0 else {
                let code = errno
                if code == EEXIST { throw Failure.alreadyExists }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            guard let after = before.publishedIdentity(handle: handle, at: url) else {
                throw Failure.publicationChanged
            }
            return (url, after.renderToken)
        }
    }

    /// Keep the existing list API for callers that don't show an error.
    static func list() async -> [Item] {
        (try? await availableItems()) ?? []
    }

    /// nil means the folder isn't configured. A failed directory read must
    /// not be reported to the picker as an empty iCloud Drive.
    static func availableItems() async throws -> [Item]? {
        guard let folder = await folder() else { return nil }
        return try await Task.detached(priority: .utility) { try list(in: folder) }.value
    }

    static func list(in folder: URL) throws -> [Item] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey,
                                      .isSymbolicLinkKey, .ubiquitousItemDownloadingStatusKey]
        let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)
        var items: [URL: Item] = [:]
        for entry in entries {
            var name = entry.lastPathComponent
            let placeholder = name.hasPrefix(".") && name.hasSuffix(".icloud")
            if placeholder { name = String(name.dropFirst().dropLast(".icloud".count)) }
            guard (name as NSString).pathExtension.lowercased() == ProjectArchive.fileExtension else { continue }
            let values = try? entry.resourceValues(forKeys: Set(keys))
            guard values?.isDirectory != true, values?.isSymbolicLink != true else { continue }
            let url = folder.appendingPathComponent(name, isDirectory: false)
            // A materializing item can appear alongside its hidden placeholder.
            // Keep one stable row, preferring the actual file's size and date.
            if placeholder, items[url] != nil { continue }
            items[url] = Item(url: url, name: (name as NSString).deletingPathExtension,
                              isDownloaded: !placeholder && values?.ubiquitousItemDownloadingStatus == .current,
                              byteCount: placeholder ? nil : values?.fileSize.map(Int64.init),
                              modified: values?.contentModificationDate)
        }
        return items.values.sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
    }

    enum DownloadState { case pending, current, failed, conflict }

    /// Never accept an evicted or older revision just because bytes still exist.
    /// Files imports can also be local or from a different document provider.
    static func state(of url: URL, requireCloud: Bool) throws -> DownloadState {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        let values: URLResourceValues
        do {
            values = try fresh.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
                .ubiquitousItemHasUnresolvedConflictsKey, .ubiquitousItemIsDownloadingKey, .ubiquitousItemDownloadingErrorKey])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .pending
        }
        if values.ubiquitousItemHasUnresolvedConflicts == true { return .conflict }
        if values.isUbiquitousItem == false { return requireCloud ? .pending : .current }
        if values.ubiquitousItemDownloadingStatus == .current { return .current }
        if values.ubiquitousItemIsDownloading == true { return .pending }
        if values.ubiquitousItemDownloadingError != nil { return .failed }
        if !requireCloud, values.isUbiquitousItem != true, values.ubiquitousItemDownloadingStatus == nil {
            return .current
        }
        return .pending
    }

    /// Recheck inside the coordinated read. Another device could have
    /// replaced the archive after the picker finished downloading it.
    static func checkForImport(_ state: DownloadState) throws {
        switch state {
        case .current: return
        case .conflict: throw Failure.conflict
        case .failed, .pending: throw Failure.notCurrent
        }
    }

    static func download(_ item: Item, timeout: TimeInterval = 600) async throws -> URL {
        try await waitForDownload(timeout: timeout, read: { try state(of: item.url, requireCloud: true) },
                                  start: { try FileManager.default.startDownloadingUbiquitousItem(at: item.url) })
        return item.url
    }

    static func waitForDownload(timeout: TimeInterval,
                                read: () throws -> DownloadState, start: () throws -> Void) async throws {
        try Task.checkCancellation()
        let initial = try read()
        if initial == .current || initial == .conflict { return try checkForImport(initial) }
        try start()
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        // Give the provider one poll to clear an error from the previous request.
        var previousError = initial == .failed
        while true {
            try Task.checkCancellation()
            let state = try read()
            if state != .pending && !(state == .failed && previousError) {
                return try checkForImport(state)
            }
            previousError = false
            guard ContinuousClock.now < deadline else { throw Failure.downloadTimedOut }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
    }
}
