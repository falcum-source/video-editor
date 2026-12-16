import Combine
import Darwin
import EditorCore
import Foundation

/// A draft is private to one editor. It never goes in a shared project folder,
/// version index or archive. Nothing here writes to the competing timeline.
final class ConflictDrafts: ObservableObject {
    final class Owner {
        let id = UUID()
        fileprivate var last: Project?
        fileprivate var revision: MediaFileIdentity?
        fileprivate weak var drafts: ConflictDrafts?

        deinit {
            guard revision != nil else { return }
            // An iPad window can disappear while another one is already on Home.
            DispatchQueue.main.async { [weak drafts] in drafts?.refresh() }
        }
    }
    private struct Active { weak var owner: Owner? }

    struct Entry: Identifiable, Equatable, Sendable {
        let id: UUID
        let project: UUID
        let name: String?
        let date: Date
        fileprivate let revision: MediaFileIdentity
    }

    private struct Draft: Codable {
        let project: Project
        let sources: [UUID: String]
    }

    private let root: URL
    private var active: [UUID: Active] = [:]
    private var recovering = Set<UUID>()
    @Published private(set) var available: [Entry] = []

    private let publish: (Data, URL, MediaFileIdentity?) throws -> MediaFileIdentity

    init(root: URL, publish: @escaping (Data, URL, MediaFileIdentity?) throws -> MediaFileIdentity = ProjectWrite.publish) {
        self.root = root
        self.publish = publish
    }

    private func file(_ project: UUID, _ owner: UUID) -> URL {
        root.appendingPathComponent(project.uuidString).appendingPathComponent(owner.uuidString + ".json")
    }

    // Also used off main during media cleanup. Keep pending files while a
    // recovery depends on them, including between launch and Home appearing.
    static func protects(_ project: UUID, root: URL) -> Bool {
        let folder = root.appendingPathComponent(project.uuidString)
        do {
            return try FileManager.default.contentsOfDirectory(atPath: folder.path).contains { name in
                name.hasSuffix(".json") && UUID(uuidString: String(name.dropLast(5))) != nil
            }
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return false
        } catch { return true }
    }

    func protects(_ project: UUID) -> Bool { Self.protects(project, root: root) }

    func keep(_ project: Project, for owner: Owner, revision: (MediaItem) -> MediaFileIdentity?) throws {
        let url = file(project.id, owner.id)
        if owner.last == project, let saved = owner.revision, saved == MediaFileIdentity.readOnWorker(url) { return }
        var sources: [UUID: String] = [:]
        for item in project.media where item.hasFile && !item.fileName.isEmpty {
            sources[item.id] = revision(item)?.renderToken
        }
        // A bounded first line lets Home list drafts without parsing large timelines.
        let encoder = JSONEncoder()
        var data = try encoder.encode(String(project.name.prefix(120)))
        if data.count > 1023 { data = try encoder.encode("Untitled") }
        data.append(10)
        data.append(try encoder.encode(Draft(project: project, sources: sources)))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        owner.revision = try publish(data, url, owner.revision)
        owner.last = project
        owner.drafts = self
        active[owner.id] = Active(owner: owner)
    }

    func clear(_ owner: Owner) {
        guard let project = owner.last, let revision = owner.revision else { return }
        let url = file(project.id, owner.id)
        if MediaFileIdentity.readOnWorker(url) == revision { try? FileManager.default.removeItem(at: url) }
        owner.last = nil
        owner.revision = nil
        active[owner.id] = nil
        if FileManager.default.fileExists(atPath: url.path) { refresh() }
    }

    func refresh() {
        active = active.filter { $0.value.owner != nil }
        let folders = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        var entries: [Entry] = []
        for name in folders {
            guard let project = UUID(uuidString: name) else { continue }
            let folder = root.appendingPathComponent(name)
            for leaf in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
                guard leaf.hasSuffix(".json"), let id = UUID(uuidString: String(leaf.dropLast(5))),
                      active[id] == nil else { continue }
                let url = file(project, id)
                guard let revision = MediaFileIdentity.readOnWorker(url) else { continue }
                let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                // A transient file protection error must not offer a healthy draft as discard-only.
                let title: String?
                do { title = try Self.title(at: url) }
                catch { continue }
                entries.append(Entry(id: id, project: project, name: title, date: date ?? .distantPast, revision: revision))
            }
        }
        available = entries.sorted { $0.date > $1.date }
    }

    private static func title(at url: URL) throws -> String? {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let bytes = try file.read(upToCount: 1024), let end = bytes.firstIndex(of: 10) else { return nil }
        return try? JSONDecoder().decode(String.self, from: bytes[..<end])
    }

    func discard(_ entry: Entry) throws {
        let url = file(entry.project, entry.id)
        guard !recovering.contains(entry.id), active[entry.id]?.owner == nil,
              MediaFileIdentity.readOnWorker(url) == entry.revision, try Self.title(at: url) == entry.name,
              MediaFileIdentity.readOnWorker(url) == entry.revision else { throw ProjectStore.Failure.changed }
        try FileManager.default.removeItem(at: url)
        available.removeAll { $0.id == entry.id }
    }

    /// Keep a stable destination ID across launches. Termination between
    /// publication and draft cleanup must never create two recovered projects.
    @MainActor
    func recover(_ entry: Entry, in store: ProjectStore) async throws -> UUID {
        let url = file(entry.project, entry.id)
        guard active[entry.id]?.owner == nil, recovering.insert(entry.id).inserted else { throw ProjectStore.Failure.changed }
        defer { recovering.remove(entry.id) }
        let root = store.root
        let worker = Task.detached(priority: .userInitiated) {
            try Self.restore(entry, from: url, into: root)
        }
        try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        store.reload()
        guard store.contains(entry.id) else { throw ProjectStore.Failure.changed }
        recovering.remove(entry.id)
        try discard(entry)
        return entry.id
    }

    private static func restore(_ entry: Entry, from url: URL, into root: URL) throws {
        let files = FileManager.default
        guard MediaFileIdentity.readOnWorker(url) == entry.revision else { throw ProjectStore.Failure.changed }
        let bytes = try Data(contentsOf: url)
        guard let end = bytes.firstIndex(of: 10) else { throw CocoaError(.fileReadCorruptFile) }
        let draft = try JSONDecoder().decode(Draft.self, from: bytes[(end + 1)...])
        var copy = draft.project
        guard copy.id == entry.project, copy.format <= Project.currentFormat else { throw ProjectStore.Failure.changed }
        let destination = root.appendingPathComponent(entry.id.uuidString)
        guard !files.fileExists(atPath: destination.path) else { throw Failure.alreadyRecovered }
        let folder = root.appendingPathComponent(copy.id.uuidString)
        let media = folder.appendingPathComponent("Media")
        // Only confirmed absence or a different file should make a recording
        // offline. Losing access during recovery must preserve the draft for retry.
        func type(at url: URL) throws -> FileAttributeType? {
            do { return try files.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType }
            catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                return nil
            }
        }
        let readable = try [folder, media].allSatisfy { try type(at: $0) == .typeDirectory }
        let scratch = try files.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: root, create: true)
        defer { try? files.removeItem(at: scratch) }
        let staged = scratch.appendingPathComponent("Recovered")
        let target = staged.appendingPathComponent("Media")
        try files.createDirectory(at: target, withIntermediateDirectories: true)
        var copied = [Data: String]()
        for i in copy.media.indices where copy.media[i].hasFile {
            try Task.checkCancellation()
            let item = copy.media[i], name = item.fileName
            let source = media.appendingPathComponent(name)
            guard readable, !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0"),
                  let token = draft.sources[item.id], try type(at: source) == .typeRegular else {
                copy.media[i].fileName = ""
                continue
            }
            guard let identity = MediaFileIdentity.readOnWorker(source) else { throw ProjectStore.Failure.changed }
            guard identity.renderToken == token else {
                copy.media[i].fileName = ""
                continue
            }
            let key = Data(name.utf8)
            if copied[key] == token { continue }
            let output = target.appendingPathComponent(name)
            guard !files.fileExists(atPath: output.path) else { throw ProjectStore.Failure.changed }
            _ = try VerifiedShare.copy(source, token: token, to: output, limit: .max, copyOnWrite: VerifiedShare.clone)
            copied[key] = token
        }
        copy.id = entry.id
        copy.name += " (recovered)"
        try ProjectStore.write(ProjectFile.encode(copy), to: staged.appendingPathComponent("project.json"))
        try Task.checkCancellation()
        guard MediaFileIdentity.readOnWorker(url) == entry.revision,
              renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw ProjectStore.Failure.changed }
    }

    enum Failure: LocalizedError {
        case alreadyRecovered
        var errorDescription: String? { "A project already exists for this draft. Check the recovered copy before discarding the draft." }
    }
}
