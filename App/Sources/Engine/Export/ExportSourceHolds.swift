import EditorCore
import Foundation

/// One store's queue and open editors share their project folders. The queue file
/// rebuilds these holds at launch. There is no second on-disk index to go stale.
final class ExportSourceHolds: @unchecked Sendable {
    private let lock = NSLock()
    private let conflictFolder: URL?

    init(conflictFolder: URL? = nil) { self.conflictFolder = conflictFolder }

    private var editors: [UUID: Set<UUID>] = [:]
    private var queued: [UUID: Set<String>] = [:]
    private var uncertain = false
    // The runner checks store membership even for titles and legacy jobs
    // without snapshots. Keep only pending project IDs, not completed shares.
    private var persisted = Set<UUID>()
    private var active = Set<UUID>()

    private static func pending(_ queue: ExportQueue) -> Set<UUID> {
        Set(queue.items.lazy.filter { $0.status.isPending }.map(\.projectID))
    }

    func needsProject(_ id: UUID) -> Bool {
        lock.withLock { persisted.contains(id) || active.contains(id) }
    }

    /// A pending snapshot can contain a take never saved in project.json.
    /// Use the same holds as media cleanup, including a cancelled job's reader.
    func protectsRecording(project: UUID, name: String) -> Bool {
        lock.withLock { uncertain || queued[project]?.contains(name.uppercased()) == true }
    }

    /// A failed save leaves two possible queues, in memory and on disk. Defer
    /// cleanup until a successful save reconciles them. Also covers unreadable JSON.
    func deferCleanup(queue: ExportQueue? = nil, rendering: Project? = nil) {
        lock.withLock {
            uncertain = true
            if let queue {
                active = Self.pending(queue)
                if let rendering { active.insert(rendering.id) }
            }
        }
    }

    func saved(_ queue: ExportQueue, rendering: Project?) {
        var sources: [UUID: Set<String>] = [:]
        func include(_ project: Project) {
            for item in project.media where !item.fileName.isEmpty {
                sources[project.id, default: []].insert(item.fileName.uppercased())
            }
        }
        for item in queue.items where item.status.isPending {
            if let snapshot = item.snapshot { include(snapshot) }
        }
        // A cancelled item may still have an active reader until its job unwinds.
        if let rendering { include(rendering) }
        lock.withLock {
            queued = sources
            persisted = Self.pending(queue)
            active = persisted
            if let rendering { active.insert(rendering.id) }
            uncertain = false
        }
    }

    func opened(_ editor: UUID, project: UUID) {
        lock.withLock { _ = editors[project, default: []].insert(editor) }
    }

    func released(_ editor: UUID, project: UUID) {
        lock.withLock {
            editors[project]?.remove(editor)
            if editors[project]?.isEmpty == true { editors[project] = nil }
        }
    }

    /// Another window can still undo an edit or be restoring a saved version.
    /// Keep the check and deletion together even when teardown runs off main.
    func sweep(project: UUID, editor: UUID, _ perform: (Set<String>) -> Void) {
        lock.withLock {
            guard !uncertain, editors[project]?.allSatisfy({ $0 == editor }) != false else { return }
            if let conflictFolder, ConflictDrafts.protects(project, root: conflictFolder) { return }
            perform(queued[project] ?? [])
        }
    }
}
