import EditorCore
import Foundation

/// One store's queue and open editors share their project folders. The queue file
/// rebuilds these holds at launch. There is no second on-disk index to go stale.
final class ExportSourceHolds: @unchecked Sendable {
    private let lock = NSLock()
    private var editors: [UUID: Set<UUID>] = [:]
    private var queued: [UUID: Set<String>] = [:]
    private var uncertain = false

    /// A failed save leaves two possible queues, in memory and on disk. Defer
    /// cleanup until a successful save reconciles them. Also covers unreadable JSON.
    func deferCleanup() {
        lock.withLock { uncertain = true }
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
            perform(queued[project] ?? [])
        }
    }
}
