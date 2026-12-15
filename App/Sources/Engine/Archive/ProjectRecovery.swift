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
            let health = ProjectFileHealth.check(try? Data(contentsOf: entry.appendingPathComponent("project.json")))
            guard health.needsRecovery else { continue }
            let versionsFolder = entry.appendingPathComponent(VersionIndex.folderName, isDirectory: true)
            let index = VersionKeeper.readIndex(versionsFolder)
            // A folder with no project file and no versions is no project (something else left it there).
            if health == .missing && index.versions.isEmpty { continue }
            let found = index.newestReadable { try? Data(contentsOf: versionsFolder.appendingPathComponent($0.fileName)) }
            let summaryName = (try? Data(contentsOf: entry.appendingPathComponent("summary.json")))
                .flatMap { try? SummaryFile.decode($0) }?.name
            out.append(ProjectRecovery(id: id, name: summaryName ?? found?.project.name, health: health,
                                       version: found?.version))
        }
        return out.sorted { ($0.name ?? "") < ($1.name ?? "") }
    }

    /// Puts the newest readable version in place of the damaged project file. The damaged file is kept aside in
    /// the project's folder as `project.damaged-<date>.json` (nothing reads it; it is there for a closer look).
    func recover(in root: URL) throws {
        guard let version else { throw ProjectStore.Failure.noSuchProject }
        let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
        let versions = folder.appendingPathComponent(VersionIndex.folderName, isDirectory: true)
        var project = try ProjectFile.decode(Data(contentsOf: versions.appendingPathComponent(version.fileName)))
        project.id = id
        let files = FileManager.default
        let file = folder.appendingPathComponent("project.json")
        if files.fileExists(atPath: file.path) {
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            try files.moveItem(at: file, to: folder.appendingPathComponent("project.damaged-\(stamp).json"))
        }
        try ProjectStore.write(ProjectFile.encode(project), to: file)
        // The list's summary described the damaged file: made again from the recovered one.
        try? files.removeItem(at: folder.appendingPathComponent("summary.json"))
    }
}
