import Foundation

// The export queue: several exports (other presets, an in-to-out range, other projects) waiting their turn and run
// one at a time by the engine (App/Sources/Engine/Export/ExportQueueRunner.swift). Plain values, saved as JSON so
// the queue outlives the app: an export the app was ended in the middle of goes back to waiting and starts again
// from the beginning (a half-written file can't be continued). Docs: docs/effects-and-keyframes.md, "Export".

/// Where a queued export is in its life.
public enum ExportQueueStatus: Hashable, Codable, Sendable {
    case waiting
    case running
    /// The file's name in the exports folder.
    case finished(fileName: String)
    /// With a sentence for the user.
    case failed(String)
    case cancelled

    /// Waiting or running: not done yet.
    public var isPending: Bool { self == .waiting || self == .running }
    public var isDone: Bool { !isPending }
}

/// One queued export.
public struct ExportQueueItem: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var projectID: UUID
    public var projectName: String
    /// What to show ("TikTok 1080×1920", "Custom"…).
    public var title: String
    /// The `PlatformPreset` or `ExportPreset` it came from, if any.
    public var presetID: String?
    public var settings: ExportSettings
    /// The project as it was when queued: later edits don't change what this export makes. nil: the saved project
    /// as it is when the export starts.
    public var snapshot: Project?
    /// How long the export is (the resolved range), for the overall progress.
    public var duration: Time
    public var status: ExportQueueStatus
    /// 0…1 while running.
    public var progress: Double
    /// How many times it started (a restart after the app was ended or the system stopped it counts).
    public var attempts: Int
    /// Which pass of a size-targeted export (2: the corrected second pass, `ExportSizeTarget.corrected`).
    public var pass: Int
    public var added: Date
    public var ended: Date?
    /// Which batch it belongs to: items queued while others were waiting share one, for the overall progress.
    public var batch: Int
    /// The file's name in the exports folder, set when it starts (so a half-written file can be found after the app
    /// was ended).
    public var outputName: String?

    public init(id: UUID = UUID(), projectID: UUID, projectName: String, title: String, presetID: String? = nil,
                settings: ExportSettings, snapshot: Project? = nil, duration: Time, status: ExportQueueStatus = .waiting,
                progress: Double = 0, attempts: Int = 0, pass: Int = 1, added: Date = Date(), ended: Date? = nil,
                batch: Int = 0) {
        self.id = id; self.projectID = projectID; self.projectName = projectName; self.title = title
        self.presetID = presetID; self.settings = settings; self.snapshot = snapshot; self.duration = duration
        self.status = status; self.progress = progress; self.attempts = attempts; self.pass = pass
        self.added = added; self.ended = ended; self.batch = batch
    }

    /// A queued export of a project as it is now. Throws `ExportSettingsError` when the settings can't export it
    /// (empty range, too large, target size too small), so nothing that can't work is queued.
    public init(project: Project, settings: ExportSettings, title: String, presetID: String? = nil,
                keepSnapshot: Bool = true, added: Date = Date()) throws {
        let resolved = try settings.resolved(for: project)
        self.init(projectID: project.id, projectName: project.name, title: title, presetID: presetID,
                  settings: settings, snapshot: keepSnapshot ? project : nil, duration: resolved.range.duration,
                  added: added)
    }

    /// The part of the overall work done, 0…1: finished, failed and cancelled count as done.
    var done: Double {
        switch status {
        case .waiting: return 0
        case .running: return min(1, max(0, progress.isFinite ? progress : 0))
        case .finished, .failed, .cancelled: return 1
        }
    }
}

/// The queue: in order, the first waiting one runs next.
public struct ExportQueue: Hashable, Codable, Sendable {
    public static let currentFormat = 1
    /// After this many starts an export that keeps being stopped is marked failed instead of tried again.
    public static let maxAttempts = 3

    public var format: Int = ExportQueue.currentFormat
    public var items: [ExportQueueItem] = []
    /// Paused by the user: nothing new starts (a running export finishes).
    public var isPaused: Bool = false
    var lastBatch: Int = 0

    public init(items: [ExportQueueItem] = [], isPaused: Bool = false) {
        self.items = items; self.isPaused = isPaused
        lastBatch = items.map(\.batch).max() ?? 0
    }

    private enum CodingKeys: String, CodingKey { case format, items, isPaused, lastBatch }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decodeIfPresent(Int.self, forKey: .format) ?? 1
        items = try c.decodeIfPresent([ExportQueueItem].self, forKey: .items) ?? []
        isPaused = try c.decodeIfPresent(Bool.self, forKey: .isPaused) ?? false
        lastBatch = try c.decodeIfPresent(Int.self, forKey: .lastBatch) ?? (items.map(\.batch).max() ?? 0)
    }

    public func item(_ id: UUID) -> ExportQueueItem? { items.first { $0.id == id } }
    public var running: ExportQueueItem? { items.first { $0.status == .running } }
    public var waiting: [ExportQueueItem] { items.filter { $0.status == .waiting } }
    public var hasPending: Bool { items.contains { $0.status.isPending } }

    /// What starts next: the first waiting export, when nothing runs and the queue isn't paused.
    public var next: ExportQueueItem? {
        guard !isPaused, running == nil else { return nil }
        return items.first { $0.status == .waiting }
    }

    /// The items of the batch going on (or the last one): what the overall progress is over.
    public var currentBatch: [ExportQueueItem] { items.filter { $0.batch == lastBatch && $0.status != .cancelled } }

    /// 0…1 over the current batch, each export weighted by its length (a 10-minute video counts more than a clip).
    public var overallProgress: Double {
        let batch = currentBatch
        guard !batch.isEmpty else { return 0 }
        let weights = batch.map { max($0.duration.seconds, 0.1) }
        let total = weights.reduce(0, +)
        let done = zip(batch, weights).reduce(0.0) { $0 + $1.0.done * $1.1 }
        return total > 0 ? min(1, done / total) : 0
    }

    // MARK: Changes

    /// Adds at the end (or at `index`). A new batch starts when nothing was pending.
    public mutating func add(_ item: ExportQueueItem, at index: Int? = nil) {
        var item = item
        if !hasPending { lastBatch += 1 }
        item.batch = lastBatch
        item.status = .waiting
        item.progress = 0
        if let index { items.insert(item, at: min(max(0, index), items.count)) } else { items.append(item) }
    }

    /// Takes an export out of the list. A running one is only taken out once it has stopped: false then.
    @discardableResult
    public mutating func remove(_ id: UUID) -> Bool {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].status != .running else { return false }
        items.remove(at: i)
        return true
    }

    /// Takes out every export that is done (finished, failed, cancelled).
    public mutating func removeDone() { items.removeAll { $0.status.isDone } }

    /// Moves exports as a list's drag does (SwiftUI's `onMove`): `offsets` are the moved rows, `destination` the row
    /// they go before, both counted in the list as it was.
    public mutating func move(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        let valid = offsets.filter { $0 >= 0 && $0 < items.count }
        guard !valid.isEmpty else { return }
        let moving = valid.map { items[$0] }
        let before = valid.filter { $0 < destination }.count
        for i in valid.sorted(by: >) { items.remove(at: i) }
        let at = min(max(0, destination - before), items.count)
        items.insert(contentsOf: moving, at: at)
    }

    /// Moves one export to a place in the list.
    public mutating func move(_ id: UUID, to index: Int) {
        guard let from = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items.remove(at: from)
        items.insert(item, at: min(max(0, index), items.count))
    }

    /// Cancels a waiting export at once; a running one is marked cancelled and the engine stops it.
    public mutating func cancel(_ id: UUID, at date: Date = Date()) {
        update(id) {
            guard $0.status.isPending else { return }
            $0.status = .cancelled
            $0.ended = date
        }
    }

    /// Puts a failed or cancelled export back in line, from the start.
    public mutating func retry(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }),
              items[i].status != .running, items[i].status != .waiting else { return }
        var item = items.remove(at: i)
        item.attempts = 0
        item.pass = 1
        item.ended = nil
        if case .finished = item.status { item.settings.sizeTarget?.correction = 1 }
        add(item, at: i)
    }

    public mutating func setOutputName(_ id: UUID, _ name: String) {
        update(id) { $0.outputName = name }
    }

    /// The engine starts an export.
    public mutating func start(_ id: UUID) {
        update(id) {
            $0.status = .running
            $0.progress = 0
            $0.attempts += 1
        }
    }

    public mutating func setProgress(_ id: UUID, _ progress: Double) {
        update(id) {
            guard $0.status == .running, progress.isFinite else { return }
            $0.progress = min(1, max(0, progress))
        }
    }

    public mutating func finish(_ id: UUID, fileName: String, at date: Date = Date()) {
        update(id) {
            guard $0.status == .running else { return }
            $0.status = .finished(fileName: fileName)
            $0.progress = 1
            $0.ended = date
        }
    }

    public mutating func fail(_ id: UUID, message: String, at date: Date = Date()) {
        update(id) {
            guard $0.status == .running || $0.status == .waiting else { return }
            $0.status = .failed(message)
            $0.ended = date
        }
    }

    /// A size-targeted export came out too large: it runs again at once with the corrected budget (pass 2). False
    /// when it fits, has no target, or already had its second pass.
    @discardableResult
    public mutating func needsSecondPass(_ id: UUID, actualBytes: Int64) -> Bool {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].status == .running, items[i].pass < 2,
              let target = items[i].settings.sizeTarget, let corrected = target.corrected(actualBytes: actualBytes)
        else { return false }
        items[i].settings.sizeTarget = corrected
        items[i].pass += 1
        items[i].progress = 0
        items[i].status = .waiting
        // First in line: it was this export's turn.
        let item = items.remove(at: i)
        items.insert(item, at: items.firstIndex { $0.status == .waiting } ?? items.count)
        return true
    }

    /// The system or the app stopped a running export (the app ended, background time ran out): back to waiting,
    /// to start again from the beginning; failed once it has been started `maxAttempts` times.
    public mutating func interrupt(_ id: UUID, at date: Date = Date()) {
        update(id) {
            guard $0.status == .running else { return }
            if $0.attempts >= ExportQueue.maxAttempts {
                $0.status = .failed("The export was stopped \($0.attempts) times before it could finish. "
                    + "Keep Destinova Studio open while it exports, then try again.")
                $0.ended = date
            } else {
                $0.status = .waiting
                $0.progress = 0
            }
        }
    }

    /// After the app starts again: whatever was running when it ended goes back to waiting (or fails after too
    /// many tries). Returns how many go again.
    @discardableResult
    public mutating func recoverAfterLaunch(at date: Date = Date()) -> Int {
        var again = 0
        for item in items where item.status == .running {
            interrupt(item.id, at: date)
            if self.item(item.id)?.status == .waiting { again += 1 }
        }
        return again
    }

    private mutating func update(_ id: UUID, _ change: (inout ExportQueueItem) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[i])
    }

    // MARK: The file

    public enum FileError: Error, Equatable { case tooNew(Int) }

    public static func encode(_ queue: ExportQueue) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        var copy = queue
        copy.format = currentFormat
        return try encoder.encode(copy)
    }

    /// Reads a saved queue. Throws `FileError.tooNew` for a queue saved by a newer version of the app.
    public static func decode(_ data: Data) throws -> ExportQueue {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let queue = try decoder.decode(ExportQueue.self, from: data)
        if queue.format > currentFormat { throw FileError.tooNew(queue.format) }
        return queue
    }
}
