import Combine
import EditorCore
import Foundation
import os

/// One project's saved versions: copies of its project file in `<project>/Versions/` (EditorCore's Versions.swift
/// has the format). The list is read and changed on the main thread; files are written on a queue of their own, so
/// taking a version never holds up editing. Observe it to redraw a versions list.
final class VersionKeeper: ObservableObject {
    let folder: URL
    /// Newest first.
    @Published private(set) var versions: [ProjectVersion] = []
    private var index: VersionIndex
    // A reopened editor and the store must see the previous editor's writes, even after
    // its keeper is released. Retain a serial queue only while this project has work.
    private static let lock = NSLock()
    private static var pending: [String: (queue: DispatchQueue, count: Int)] = [:]

    private static func enqueue(in folder: URL, _ write: @escaping () throws -> Void) {
        let key = folder.standardizedFileURL.path
        lock.withLock {
            let queue = pending[key]?.queue ?? DispatchQueue(label: "com.destinovacall.editor.versions", qos: .utility)
            pending[key] = (queue, (pending[key]?.count ?? 0) + 1)
            queue.async {
                defer {
                    lock.withLock {
                        pending[key]?.count -= 1
                        if pending[key]?.count == 0 { pending[key] = nil }
                    }
                }
                // A stale editor must never recreate a deleted project or its recovery data.
                let project = folder.deletingLastPathComponent().appendingPathComponent("project.json")
                guard FileManager.default.fileExists(atPath: project.path) else { return }
                do {
                    if !FileManager.default.fileExists(atPath: folder.path) {
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                    }
                    try write()
                } catch {
                    importLog.error("Couldn't write a project version: \(String(describing: error), privacy: .public)")
                }
            }
        }
    }

    private static func drain(_ folder: URL) {
        let key = folder.standardizedFileURL.path
        let queue = lock.withLock { pending[key]?.queue }
        queue?.sync {}
    }

    static func flush(projectFolder: URL) {
        drain(projectFolder.appendingPathComponent(VersionIndex.folderName, isDirectory: true))
    }

    func flush() { Self.drain(folder) }

    /// Automatic versions older than this go even under the limit.
    static let maxAutomaticAge: TimeInterval = 60 * 24 * 60 * 60

    init(projectFolder: URL) {
        folder = projectFolder.appendingPathComponent(VersionIndex.folderName, isDirectory: true)
        index = VersionKeeper.readIndex(folder)
        versions = index.versions
    }

    // MARK: Taking versions

    /// Keeps the project as a version now. Nothing is kept when the newest version already holds exactly this
    /// project (that one is given back instead), unless it is the user's own (`.manual`).
    @discardableResult
    func take(_ project: Project, kind: VersionKind, name: String, now: Date = Date()) -> ProjectVersion? {
        guard let data = try? ProjectFile.encode(project) else { return nil }
        let fingerprint = VersionIndex.fingerprint(data)
        if kind != .manual, index.isUnchanged(fingerprint: fingerprint) { return index.newest }
        let version = ProjectVersion(name: name, kind: kind, created: now, project: project, byteCount: data.count,
                                     fingerprint: fingerprint)
        let pruned = index.add(version, maxAge: VersionKeeper.maxAutomaticAge, now: now)
        versions = index.versions
        let list = index, folder = self.folder
        VersionKeeper.enqueue(in: folder) {
            try data.write(to: folder.appendingPathComponent(version.fileName), options: .atomic)
            try list.encoded().write(to: folder.appendingPathComponent(VersionIndex.indexFileName), options: .atomic)
            for old in pruned { try? FileManager.default.removeItem(at: folder.appendingPathComponent(old.fileName)) }
        }
        return version
    }

    /// After each save: an automatic version when the last one is a few minutes old and the project changed.
    func projectSaved(_ project: Project, now: Date = Date()) {
        guard index.automaticIsDue(now: now) else { return }
        take(project, kind: .automatic, name: VersionIndex.automaticName, now: now)
    }

    // MARK: Reading and tidying

    /// A version's project. Waits for files still being written.
    func project(of version: ProjectVersion) throws -> Project {
        flush()
        return try ProjectFile.decode(Data(contentsOf: folder.appendingPathComponent(version.fileName)))
    }

    func remove(_ id: UUID) {
        guard let gone = index.remove(id) else { return }
        versions = index.versions
        writeIndex(removing: [gone])
    }

    /// Renames a version; it then counts as the user's own and is never pruned. False for a blank name.
    @discardableResult
    func rename(_ id: UUID, to name: String) -> Bool {
        guard index.rename(id, to: name) else { return false }
        versions = index.versions
        writeIndex(removing: [])
        return true
    }

    private func writeIndex(removing gone: [ProjectVersion]) {
        let list = index, folder = self.folder
        VersionKeeper.enqueue(in: folder) {
            try list.encoded().write(to: folder.appendingPathComponent(VersionIndex.indexFileName), options: .atomic)
            for old in gone { try? FileManager.default.removeItem(at: folder.appendingPathComponent(old.fileName)) }
        }
    }

    /// The list in a Versions folder. When `index.json` is missing or can't be read, the version files themselves
    /// are listed (by their dates), so a damaged list never hides the copies. Safe from any thread.
    static func readIndex(_ folder: URL) -> VersionIndex {
        drain(folder)
        if let data = try? Data(contentsOf: folder.appendingPathComponent(VersionIndex.indexFileName)),
           let index = try? VersionIndex.decode(data) {
            return index
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: folder,
                                                                   includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var found: [ProjectVersion] = []
        for file in files where file.pathExtension == "json" && file.lastPathComponent != VersionIndex.indexFileName {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  let data = try? Data(contentsOf: file), let project = try? ProjectFile.decode(data) else { continue }
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            found.append(ProjectVersion(id: id, name: VersionIndex.automaticName, kind: .automatic, created: date,
                                        project: project, byteCount: data.count,
                                        fingerprint: VersionIndex.fingerprint(data)))
        }
        return VersionIndex(versions: found)
    }
}
