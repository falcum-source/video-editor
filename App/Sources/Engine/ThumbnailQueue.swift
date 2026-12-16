/// One ticket per consumer, one decode per source frame. Owned by the
/// main-thread cache. Removing a recycled tile costs constant time, even
/// with decoding paused and a long recording under a moving playhead.
final class ThumbnailQueue<Key: Hashable, Picture> {
    typealias Callback = (Picture?) -> Void

    struct Ticket {
        fileprivate let key: Key
        fileprivate let id: UInt64
    }

    struct Job {
        let key: Key
        fileprivate let id: UInt64
    }

    private final class Entry {
        let job: Job
        var callbacks: [UInt64: Callback] = [:]
        var interactive: Bool
        var running = false
        weak var previous: Entry?
        var next: Entry?

        init(job: Job, interactive: Bool) {
            self.job = job
            self.interactive = interactive
        }
    }

    private final class Lane {
        var first: Entry?
        var last: Entry?

        func append(_ entry: Entry) {
            entry.previous = last
            last?.next = entry
            if first == nil { first = entry }
            last = entry
        }

        func unlink(_ entry: Entry) {
            if first === entry { first = entry.next }
            if last === entry { last = entry.previous }
            entry.previous?.next = entry.next
            entry.next?.previous = entry.previous
            entry.previous = nil
            entry.next = nil
        }
    }

    private let tiles = Lane(), trim = Lane()
    private let limit: Int
    private var entries: [Key: Entry] = [:]
    private var serial: UInt64 = 0
    private var consecutiveTrims = 0
    private(set) var active: Set<Key> = []
    var pending: Int { entries.count - active.count }
    var canStart: Bool { pending > 0 && active.count < limit }

    init(limit: Int = 2) {
        self.limit = max(1, limit)
    }

    @discardableResult
    func add(_ key: Key, interactive: Bool = false, callback: @escaping Callback) -> Ticket {
        serial &+= 1
        let entry: Entry
        if let existing = entries[key] {
            entry = existing
            if interactive && !entry.running && !entry.interactive {
                tiles.unlink(entry)
                entry.interactive = true
                trim.append(entry)
            }
        } else {
            entry = Entry(job: Job(key: key, id: serial), interactive: interactive)
            entries[key] = entry
            (interactive ? trim : tiles).append(entry)
        }
        entry.callbacks[serial] = callback
        return Ticket(key: key, id: serial)
    }

    func cancel(_ ticket: Ticket) {
        guard let entry = entries[ticket.key],
              entry.callbacks.removeValue(forKey: ticket.id) != nil,
              entry.callbacks.isEmpty, !entry.running else { return }
        (entry.interactive ? trim : tiles).unlink(entry)
        entries[ticket.key] = nil
    }

    func start() -> Job? {
        guard canStart else { return nil }
        // A continuous slip drag should still let the timeline fill in.
        let preferTrim = trim.first != nil && (tiles.first == nil || consecutiveTrims < 3)
        let lane = preferTrim ? trim : tiles
        guard let entry = lane.first else { return nil }
        consecutiveTrims = preferTrim ? min(3, consecutiveTrims + 1) : 0
        lane.unlink(entry)
        entry.running = true
        active.insert(entry.job.key)
        return entry.job
    }

    /// An old generator may finish after a project close and reopen. A
    /// matching file and sample alone never authorise that completion.
    func finish(_ job: Job) -> [Callback]? {
        guard let entry = entries[job.key], entry.running, entry.job.id == job.id else { return nil }
        entries[job.key] = nil
        active.remove(job.key)
        return Array(entry.callbacks.values)
    }

    func removeAll() -> [Callback] {
        while let entry = tiles.first { tiles.unlink(entry) }
        while let entry = trim.first { trim.unlink(entry) }
        let callbacks = entries.values.flatMap { $0.callbacks.values }
        entries.removeAll()
        active.removeAll()
        consecutiveTrims = 0
        return callbacks
    }
}
