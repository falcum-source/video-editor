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
        case unavailable, downloadTimedOut

        var errorDescription: String? {
            switch self {
            case .unavailable: return "iCloud Drive isn't available. Check that you're signed in to iCloud and iCloud Drive is on."
            case .downloadTimedOut: return "The file couldn't be downloaded from iCloud. Try again with a better connection."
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

    /// Copies an archive into the iCloud folder (replacing one of the same name); gives its place there. iCloud
    /// uploads it by itself.
    static func save(_ archive: URL) async throws -> URL {
        guard let folder = await folder() else { throw Failure.unavailable }
        let target = folder.appendingPathComponent(archive.lastPathComponent, isDirectory: false)
        try await Task.detached(priority: .userInitiated) {
            var coordinationError: NSError?
            var copyError: Error?
            NSFileCoordinator().coordinate(writingItemAt: target, options: .forReplacing, error: &coordinationError) { url in
                do {
                    try? FileManager.default.removeItem(at: url)
                    try FileManager.default.copyItem(at: archive, to: url)
                } catch {
                    copyError = error
                }
            }
            if let error = (coordinationError as Error?) ?? copyError { throw error }
        }.value
        return target
    }

    /// The archives in the iCloud folder, newest first (also those not downloaded yet). Empty when iCloud isn't
    /// available.
    static func list() async -> [Item] {
        guard let folder = await folder() else { return [] }
        return await Task.detached(priority: .utility) { () -> [Item] in
            let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey,
                                          .ubiquitousItemDownloadingStatusKey]
            let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
            var out: [Item] = []
            for entry in entries {
                var name = entry.lastPathComponent
                var url = entry
                var downloaded = true
                // Not downloaded yet: a hidden stand-in ".Trip.destinova.icloud" next to where it will be.
                if name.hasPrefix("."), name.hasSuffix(".icloud") {
                    name = String(name.dropFirst().dropLast(".icloud".count))
                    url = folder.appendingPathComponent(name, isDirectory: false)
                    downloaded = false
                }
                guard (name as NSString).pathExtension.lowercased() == ProjectArchive.fileExtension else { continue }
                let values = try? entry.resourceValues(forKeys: Set(keys))
                if let status = values?.ubiquitousItemDownloadingStatus, status != .current { downloaded = false }
                out.append(Item(url: url, name: (name as NSString).deletingPathExtension, isDownloaded: downloaded,
                                byteCount: values?.fileSize.map { Int64($0) }, modified: values?.contentModificationDate))
            }
            return out.sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
        }.value
    }

    /// Makes sure an archive of the iCloud folder is on the device (downloading it if needed, waiting up to
    /// `timeout`), then gives its place, ready for `AppSession.importArchive(url:)`.
    static func download(_ item: Item, timeout: TimeInterval = 600) async throws -> URL {
        let url = item.url
        func isCurrent() -> Bool {
            var u = url
            u.removeAllCachedResourceValues()
            let status = (try? u.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?.ubiquitousItemDownloadingStatus
            return status == nil ? FileManager.default.fileExists(atPath: url.path) : status == .current
        }
        if isCurrent() { return url }
        try FileManager.default.startDownloadingUbiquitousItem(at: url)
        let deadline = Date().addingTimeInterval(timeout)
        while !isCurrent() {
            try Task.checkCancellation()
            guard Date() < deadline else { throw Failure.downloadTimedOut }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        return url
    }
}
