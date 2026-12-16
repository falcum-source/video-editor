import EditorCore
import Foundation

/// The controller has one inventory worker. A burst of renders or a manual
/// deletion invalidates its snapshot and requests only the last follow-up.
struct RenderCacheScan {
    private var reading = false
    private var pending: Bool?

    mutating func begin(prune: Bool) -> Bool {
        if reading {
            pending = prune
            return false
        }
        reading = true
        return true
    }

    /// Stop any outstanding pruning without abandoning a refresh of the
    /// displayed totals. A later successful render can request another pass.
    mutating func cancelPruning() {
        if reading { pending = false }
    }

    /// nil accepts this scan. Otherwise discard it and start a fresh scan
    /// using the latest request's pruning policy.
    mutating func finish() -> Bool? {
        defer { reading = false; pending = nil }
        return pending
    }
}

/// Another active editor may be decoding files under the same cache root.
/// Protect its entire folder, including while its own plan is still loading.
final class RenderCacheLease {
    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var folders: [UUID: String] = [:]
    }
    private static let registry = Registry()
    private let id = UUID()

    init(_ folder: URL) {
        let path = folder.standardizedFileURL.path
        Self.registry.lock.withLock { Self.registry.folders[id] = path }
    }

    deinit { Self.registry.lock.withLock { Self.registry.folders[id] = nil } }

    var otherFolders: Set<String> {
        Self.registry.lock.withLock {
            Set(Self.registry.folders.compactMap { $0.key == id ? nil : $0.value })
        }
    }
}

struct RenderCacheBudget: Sendable {
    struct Candidate: Sendable {
        let file: RenderFileInfo
        let folder: String
        let hash: String?
        let revision: MediaFileIdentity
    }

    let limit: Int64?
    private(set) var mine: Int64
    private(set) var total: Int64
    private(set) var candidates: ArraySlice<Candidate> = []

    /// One walk for both totals. Only sort and capture eviction candidates
    /// when actually over budget. Called off the main queue.
    init(folder: URL, files: [RenderFileInfo], limit: Int64?, keep: Set<String>, otherFolders: Set<String>) {
        self.limit = limit
        let own = folder.standardizedFileURL.path
        let prefix = own + "/"
        total = files.reduce(0) { $0 + $1.bytes }
        mine = files.reduce(0) { $0 + ($1.id.hasPrefix(prefix) ? $1.bytes : 0) }
        guard let limit, total > limit else { return }
        let protected = Set(keep.map { prefix + $0 + ".mov" })
        let others = files.lazy.filter { file in
            otherFolders.contains { file.id.hasPrefix($0 + "/") }
        }.map(\.id)
        let paths = RenderCachePlan.evictions(files, limit: limit, keep: protected.union(others))
        let lookup = Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard let file = lookup[path], let revision = MediaFileIdentity.readOnWorker(url),
                  revision.byteCount == file.bytes,
                  let values = try? url.resourceValues(forKeys: [.contentModificationDateKey]),
                  values.contentModificationDate == file.lastUsed else { continue }
            let parent = url.deletingLastPathComponent().path
            let hash = parent == own ? url.deletingPathExtension().lastPathComponent : nil
            candidates.append(Candidate(file: file, folder: parent, hash: hash, revision: revision))
        }
    }

    /// Final authorization happens between editor events. Never erase a
    /// re-render, a newly opened project, or a file reclaimed by Undo.
    mutating func removeNext(keep: Set<String>, otherFolders: Set<String>) -> String? {
        guard let candidate = candidates.popFirst(), !otherFolders.contains(candidate.folder),
              candidate.hash.map({ !keep.contains($0) }) ?? true else { return nil }
        let url = URL(fileURLWithPath: candidate.file.id)
        guard MediaFileIdentity.readOnWorker(url) == candidate.revision,
              (try? FileManager.default.removeItem(at: url)) != nil else { return nil }
        total -= candidate.file.bytes
        if candidate.hash != nil { mine -= candidate.file.bytes }
        return candidate.hash
    }
}
