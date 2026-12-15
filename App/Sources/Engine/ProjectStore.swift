import Combine
import EditorCore
import Foundation

/// The projects on this device: `root/<project id>/project.json` and `root/<project id>/Media/`.
final class ProjectStore: ObservableObject {
    /// The projects in the app's Documents/Projects folder.
    static let shared = ProjectStore(root: ProjectStore.documents.appendingPathComponent("Projects", isDirectory: true))

    let root: URL
    /// Every project that could be read, the most recently saved first.
    @Published private(set) var projects: [Project] = []

    enum Failure: LocalizedError {
        case noSuchProject, noName

        var errorDescription: String? {
            switch self {
            case .noSuchProject: return "That project is no longer on this device."
            case .noName: return "A project needs a name."
            }
        }
    }

    init(root: URL) {
        self.root = root
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        reload()
    }

    /// Reads the projects folder again.
    func reload() {
        let files = FileManager.default
        let entries = (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                      options: [.skipsHiddenFiles])) ?? []
        var found: [(project: Project, saved: Date)] = []
        for entry in entries {
            // A folder is a project only under the name this store gives it: the project's id. Anything else in
            // there (a copy of a project made in the Files app, a project that can't be read) is left alone.
            let name = entry.lastPathComponent
            guard let id = UUID(uuidString: name), id.uuidString == name else { continue }
            let file = self.file(id)
            guard let data = try? Data(contentsOf: file), let project = try? ProjectFile.decode(data),
                  project.id == id else { continue }
            let saved = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            found.append((project, saved ?? .distantPast))
        }
        found.sort { $0.saved > $1.saved }
        projects = found.map { $0.project }
    }

    func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }

    func mediaFolder(_ id: UUID) -> URL { folder(id).appendingPathComponent("Media", isDirectory: true) }

    private func file(_ id: UUID) -> URL { folder(id).appendingPathComponent("project.json", isDirectory: false) }

    /// Makes an empty project and saves it. A name of nothing but spaces becomes "Untitled".
    @discardableResult
    func create(name: String, settings: ProjectSettings = ProjectSettings()) throws -> Project {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = Project(name: name.isEmpty ? "Untitled" : name, settings: settings)
        do {
            try FileManager.default.createDirectory(at: mediaFolder(project.id), withIntermediateDirectories: true)
            try save(project)
        } catch {
            // Not half a project left behind: a folder without a project file would never be listed or removed.
            try? FileManager.default.removeItem(at: folder(project.id))
            throw error
        }
        return project
    }

    func save(_ project: Project) throws {
        let data = try ProjectFile.encode(project)
        try FileManager.default.createDirectory(at: folder(project.id), withIntermediateDirectories: true)
        // Atomic: written beside the old file and then swapped for it, so a crash half-way through can't leave a
        // damaged project behind.
        try data.write(to: file(project.id), options: .atomic)
        var list = projects
        list.removeAll { $0.id == project.id }
        list.insert(project, at: 0)
        projects = list
    }

    func delete(_ id: UUID) {
        // Only what is in the list: a project this app couldn't read is never removed.
        guard projects.contains(where: { $0.id == id }) else { return }
        try? FileManager.default.removeItem(at: folder(id))
        if !FileManager.default.fileExists(atPath: file(id).path) { projects.removeAll { $0.id == id } }
    }

    /// Throws if the project isn't in the list or the new name is nothing but spaces.
    func rename(_ id: UUID, to name: String) throws {
        guard var project = projects.first(where: { $0.id == id }) else { throw Failure.noSuchProject }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw Failure.noName }
        guard name != project.name else { return }
        project.name = name
        try save(project)
    }

    private static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }
}
