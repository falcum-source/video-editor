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
    @Published private(set) var writeWarning: String?
    private var index: VersionIndex
    private var indexData: Data?
    private static let changed = Notification.Name("VersionKeeper.indexChanged")
    private var observer: NSObjectProtocol?

    // Shared between windows with the same optimistic list. A late failure
    // must never roll a newer, independently committed list back.
    private final class Write: @unchecked Sendable {
        private let lock = NSLock()
        private var failed = false
        var didFail: Bool { lock.withLock { failed } }

        func fail() {
            lock.withLock { failed = true }
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: VersionKeeper.changed, object: self)
            }
        }
    }
    private var latest: Write?
    private let writeList: (Data, URL) throws -> Void

    // A reopened editor and the store must see the previous editor's writes, even after
    // its keeper is released. Retain a serial queue only while this project has work.
    private static let lock = NSLock()
    private static var pending: [String: (queue: DispatchQueue, count: Int)] = [:]

    private static func enqueue(in folder: URL, attempt: Write, _ write: @escaping () throws -> Void) {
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
                guard FileManager.default.fileExists(atPath: project.path) else { attempt.fail(); return }
                do {
                    if !FileManager.default.fileExists(atPath: folder.path) {
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                    }
                    try write()
                } catch {
                    attempt.fail()
                    importLog.error("Couldn't write a project version.")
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

    func flush() {
        Self.drain(folder)
        reconcileFailure()
    }

    /// Automatic versions older than this go even under the limit.
    static let maxAutomaticAge: TimeInterval = 60 * 24 * 60 * 60

    init(projectFolder: URL, writeList: @escaping (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }) {
        self.writeList = writeList
        folder = projectFolder.appendingPathComponent(VersionIndex.folderName, isDirectory: true)
        let saved = Self.loadIndex(folder)
        index = saved.index
        indexData = saved.data
        versions = index.versions
        // Two windows can share one unchanged project.json while independently naming
        // versions. Publish pending mutations synchronously before the next edit.
        observer = NotificationCenter.default.addObserver(forName: Self.changed, object: nil, queue: nil) { [weak self] note in
            guard let self else { return }
            if let attempt = note.object as? Write {
                if self.latest === attempt { self.reconcileFailure() }
                return
            }
            guard let peer = note.object as? VersionKeeper, peer !== self,
                  peer.folder.standardizedFileURL.path == self.folder.standardizedFileURL.path else { return }
            self.latest = peer.latest
            self.writeWarning = peer.writeWarning
            self.index = peer.index
            self.indexData = peer.indexData
            self.versions = peer.index.versions
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    // Explicit reads and immediate retries can beat the main-queue callback.
    // Reload only on failure, after any dependent writes have also settled.
    private func reconcileFailure() {
        guard latest?.didFail == true else { return }
        let saved = Self.loadIndex(folder)
        latest = nil
        index = saved.index
        indexData = saved.data
        writeWarning = "Couldn’t update Versions. Check storage and try again."
        NotificationCenter.default.post(name: Self.changed, object: self)
        versions = index.versions
    }

    // MARK: Taking versions

    /// Keeps the project as a version now. Nothing is kept when the newest version already holds exactly this
    /// project (that one is given back instead), unless it is the user's own (`.manual`).
    @discardableResult
    func take(_ project: Project, kind: VersionKind, name: String, now: Date = Date(),
              keeping reviewed: UUID? = nil) -> ProjectVersion? {
        reconcileFailure()
        guard let data = try? ProjectFile.encode(project) else { return nil }
        let fingerprint = VersionIndex.fingerprint(data)
        if kind != .manual, index.isUnchanged(fingerprint: fingerprint) { return index.newest }
        let version = ProjectVersion(name: name, kind: kind, created: now, project: project, byteCount: data.count,
                                     fingerprint: fingerprint)
        var next = index
        var pruned = next.add(version, maxAge: VersionKeeper.maxAutomaticAge, now: now)
        // Preparing a restore must not delete the very version being reviewed
        // if the restore is cancelled. Normal pruning resumes on the next save.
        if let reviewed, let i = pruned.firstIndex(where: { $0.id == reviewed }) {
            next = VersionIndex(versions: next.versions + [pruned.remove(at: i)])
        }
        let file = folder.appendingPathComponent(version.fileName)
        let accepted = writeIndex(next, removing: pruned, snapshot: (data, file))
        return accepted ? version : nil
    }

    /// After each save: an automatic version when the last one is a few minutes old and the project changed.
    func projectSaved(_ project: Project, now: Date = Date()) {
        reconcileFailure()
        guard index.automaticIsDue(now: now) else { return }
        take(project, kind: .automatic, name: VersionIndex.automaticName, now: now)
    }

    // MARK: Reading and tidying

    struct Changed: LocalizedError {
        var errorDescription: String? { "This version changed or was deleted. Check the Versions list and try again." }
    }

    // A second window may have pinned or renamed this exact snapshot while
    // a prompt was visible. Creation dates lose fractions on disk, so compare
    // the stable payload identity and the two mutable fields instead.
    func isCurrent(_ reviewed: ProjectVersion) -> Bool {
        guard let current = index.version(reviewed.id) else { return false }
        return current.name == reviewed.name && current.kind == reviewed.kind &&
            current.fingerprint == reviewed.fingerprint && current.byteCount == reviewed.byteCount
    }

    struct BackupFailed: LocalizedError {
        var errorDescription: String? { "Couldn’t save the current edit as a version. Check storage and try again." }
    }

    /// Wait off the main thread for the safety copy and its index. A reused
    /// automatic version must still have its original bytes on disk.
    @MainActor
    func saveBeforeRestoring(_ project: Project, target: ProjectVersion,
                             verifySources: @MainActor () async throws -> Void = {}) async throws {
        try Task.checkCancellation()
        reconcileFailure()
        guard isCurrent(target) else { throw Changed() }
        guard let backup = take(project, kind: .beforeOperation, name: VersionIndex.beforeName("Restore version"),
                                keeping: target.id) else { throw BackupFailed() }
        let folder = self.folder
        let valid = await Task.detached(priority: .userInitiated) {
            Self.drain(folder)
            guard let bytes = try? Data(contentsOf: folder.appendingPathComponent(VersionIndex.indexFileName)),
                  let saved = try? VersionIndex.decode(bytes) else { return false }
            for version in [backup, target] {
                guard let entry = saved.version(version.id), entry.kind == version.kind, entry.name == version.name,
                      entry.fingerprint == version.fingerprint, entry.byteCount == version.byteCount,
                      let data = try? Data(contentsOf: folder.appendingPathComponent(version.fileName)),
                      data.count == version.byteCount, VersionIndex.fingerprint(data) == version.fingerprint else { return false }
            }
            return true
        }.value
        // Files may have changed during the safety copy. A second window
        // can still remove either version while the recordings are checked.
        if valid {
            try Task.checkCancellation()
            try await verifySources()
        }
        try Task.checkCancellation()
        reconcileFailure()
        guard isCurrent(target) else { throw Changed() }
        guard valid, isCurrent(backup) else { throw BackupFailed() }
    }

    /// A version's project. Waits for files still being written.
    func project(of version: ProjectVersion) throws -> Project {
        flush()
        if let indexData {
            let current = try Data(contentsOf: folder.appendingPathComponent(VersionIndex.indexFileName))
            guard current == indexData else { throw CocoaError(.fileReadCorruptFile) }
        }
        guard isCurrent(version) else { throw Changed() }
        let data = try Data(contentsOf: folder.appendingPathComponent(version.fileName))
        guard data.count == version.byteCount, VersionIndex.fingerprint(data) == version.fingerprint else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try ProjectFile.decode(data)
    }

    @discardableResult
    func remove(_ id: UUID, reviewed: ProjectVersion? = nil) -> Bool {
        reconcileFailure()
        if let reviewed, reviewed.id != id || !isCurrent(reviewed) { return false }
        var next = index
        guard let gone = next.remove(id) else { return false }
        return writeIndex(next, removing: [gone])
    }

    /// Renames a version; it then counts as the user's own and is never pruned. False for a blank name.
    @discardableResult
    func rename(_ id: UUID, to name: String, reviewed: ProjectVersion? = nil) -> Bool {
        reconcileFailure()
        if let reviewed, reviewed.id != id || !isCurrent(reviewed) { return false }
        var next = index
        guard next.rename(id, to: name) else { return false }
        return writeIndex(next, removing: [])
    }

    /// The previous write may still be queued. Compare again on the serial writer
    /// before creating or pruning files, including after an earlier write failed.
    private func writeIndex(_ next: VersionIndex, removing gone: [ProjectVersion],
                            snapshot: (data: Data, file: URL)? = nil) -> Bool {
        let folder = self.folder, expected = indexData
        let url = folder.appendingPathComponent(VersionIndex.indexFileName)
        func matchesDisk() -> Bool {
            do { return try Data(contentsOf: url) == expected }
            catch CocoaError.fileReadNoSuchFile { return expected == nil }
            catch { return false }
        }
        let project = folder.deletingLastPathComponent().appendingPathComponent("project.json")
        guard FileManager.default.fileExists(atPath: project.path) else { return false }
        let queued = Self.lock.withLock { Self.pending[folder.standardizedFileURL.path] != nil }
        guard queued || matchesDisk(), let data = try? next.encoded() else { return false }
        let attempt = Write()
        Self.enqueue(in: folder, attempt: attempt) { [writeList] in
            guard matchesDisk() else { throw CocoaError(.fileWriteFileExists) }
            if let snapshot { try snapshot.data.write(to: snapshot.file, options: .atomic) }
            do {
                guard matchesDisk() else { throw CocoaError(.fileWriteFileExists) }
                try writeList(data, url)
            } catch {
                // Without an index the fallback scan would otherwise report
                // a failed first snapshot as a successful automatic version.
                if let snapshot, matchesDisk(), (try? Data(contentsOf: snapshot.file)) == snapshot.data {
                    try? FileManager.default.removeItem(at: snapshot.file)
                }
                throw error
            }
            for old in gone { try? FileManager.default.removeItem(at: folder.appendingPathComponent(old.fileName)) }
        }
        latest = attempt
        writeWarning = nil
        index = next
        indexData = data
        NotificationCenter.default.post(name: Self.changed, object: self)
        versions = next.versions
        return true
    }

    /// The list in a Versions folder. When `index.json` is missing or can't be read, the version files themselves
    /// are listed (by their dates), so a damaged list never hides the copies. Safe from any thread.
    static func readIndex(_ folder: URL) -> VersionIndex { loadIndex(folder).index }

    private static func loadIndex(_ folder: URL) -> (index: VersionIndex, data: Data?) {
        drain(folder)
        if let data = try? Data(contentsOf: folder.appendingPathComponent(VersionIndex.indexFileName)),
           let index = try? VersionIndex.decode(data) {
            return (index, data)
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
        return (VersionIndex(versions: found), nil)
    }
}
