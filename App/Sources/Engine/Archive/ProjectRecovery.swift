import EditorCore
import Foundation

/// A project whose file can't be read (cut short by a crash or a full disk, or garbled), found when the app starts
/// (`AppSession.recoveries`). Saving is atomic (ProjectStore.write), so this should be rare; it is the safety net.
struct ProjectRecovery: Identifiable, Hashable {
    /// The project's id (its folder's name).
    let id: UUID
    /// Its name, from its summary or its newest version; nil when neither says.
    let name: String?
    let health: ProjectFileHealth
    /// The newest saved version that reads as a project: what it can be brought back to. nil: none does, and the
    /// project can't be recovered here.
    let version: ProjectVersion?
    /// When that version was taken.
    var versionDate: Date? { version?.created }
    var canRecover: Bool { version != nil }

    /// Looks through every project folder for project files that need recovery. Reads every project file: call it
    /// off the main thread.
    static func scan(_ root: URL) -> [ProjectRecovery] {
        let files = FileManager.default
        let entries = (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                      options: [.skipsHiddenFiles])) ?? []
        var out: [ProjectRecovery] = []
        for entry in entries {
            let name = entry.lastPathComponent
            guard let id = UUID(uuidString: name), id.uuidString == name else { continue }
            let file = entry.appendingPathComponent("project.json")
            guard let health = try? ProjectFileHealth.check(readProject(file)), health.needsRecovery else { continue }
            let versionsFolder = entry.appendingPathComponent(VersionIndex.folderName, isDirectory: true)
            let index = VersionKeeper.readIndex(versionsFolder)
            // A folder with no project file and no versions is no project (something else left it there).
            if health == .missing && index.versions.isEmpty { continue }
            let found = index.newestReadable { try? readVersion($0, in: versionsFolder) }
            let summaryName = (try? Data(contentsOf: entry.appendingPathComponent("summary.json")))
                .flatMap { try? SummaryFile.decode($0) }?.name
            out.append(ProjectRecovery(id: id, name: summaryName ?? found?.project.name, health: health,
                                       version: found?.version))
        }
        return out.sorted { ($0.name ?? "") < ($1.name ?? "") }
    }

    enum Failure: LocalizedError {
        case changed

        var errorDescription: String? { "This project changed since the recovery check. Its files were left alone." }
    }

    // A changed but decodable file must not hide an older intact version during the scan.
    private static func readVersion(_ version: ProjectVersion, in folder: URL) throws -> Data {
        let data = try Data(contentsOf: folder.appendingPathComponent(version.fileName))
        guard data.count == version.byteCount, VersionIndex.fingerprint(data) == version.fingerprint else {
            throw Failure.changed
        }
        return data
    }

    // Only an absent file counts as missing. A locked device or a temporary read failure must never
    // cause a working project to be replaced. Leave directories and symbolic links alone too.
    private static func readProject(_ file: URL) throws -> Data? {
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: file.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw CocoaError(.fileReadUnknown) }
        return try Data(contentsOf: file)
    }

    func recover(in root: URL) throws {
        guard let version, health.needsRecovery else { throw ProjectStore.Failure.noSuchProject }
        let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
        var coordinationError: NSError?
        var outcome: Result<Void, Error> = .failure(Failure.changed)
        // Coordinate the whole folder so the version, damaged copy and project file stay together.
        NSFileCoordinator().coordinate(writingItemAt: folder, options: [], error: &coordinationError) { directory in
            outcome = Result {
                let versions = directory.appendingPathComponent(VersionIndex.folderName, isDirectory: true)
                // A newer snapshot may have become readable since the launch
                // scan, or a removed version may still have a file on disk.
                let index = VersionKeeper.readIndex(versions)
                let latest = index.newestReadable { try? Self.readVersion($0, in: versions) }
                guard let latest, latest.version == version else { throw Failure.changed }
                var project = latest.project
                project.id = self.id
                let restored = try ProjectFile.encode(project)

                let file = directory.appendingPathComponent("project.json")
                let original = try Self.readProject(file)
                guard ProjectFileHealth.check(original) == self.health else { throw Failure.changed }
                if let original {
                    // Preserve the damaged bytes without removing the original before the atomic write succeeds.
                    let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
                    let backup = directory.appendingPathComponent("project.damaged-\(stamp)-\(UUID().uuidString).json")
                    try original.write(to: backup, options: .withoutOverwriting)
                }
                try ProjectStore.write(restored, to: file)
                try? FileManager.default.removeItem(at: directory.appendingPathComponent("summary.json"))
            }
        }
        if let coordinationError { throw coordinationError }
        try outcome.get()
    }
}
