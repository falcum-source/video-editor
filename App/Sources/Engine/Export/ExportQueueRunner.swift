import Combine
import Darwin
import EditorCore
import Foundation
import UIKit

/// Runs the export queue (EditorCore's ExportQueue): one export at a time, each from the snapshot of its project
/// taken when it was queued, into the Exports folder (Documents/Exports, which the Files app shows). The queue is
/// saved after every change and read back at the next launch. Interrupted renders restart from the beginning.
/// A completed render that may already be in Files is checked first to avoid a duplicate.
/// Keeps going in the background as long as iOS allows (ExportBackgroundTime.swift)
/// and says when an export is done with a notification when the app isn't in front.
/// Docs: docs/effects-and-keyframes.md, "Export".
@MainActor
final class ExportQueueRunner: ObservableObject {
    /// The app's queue, for the projects on the device.
    static let shared = ExportQueueRunner(store: .shared,
                                          folder: ExportQueueRunner.applicationSupport.appendingPathComponent("ExportQueue", isDirectory: true),
                                          outputFolder: ProjectStore.documents.appendingPathComponent("Exports", isDirectory: true))

    @Published private(set) var queue = ExportQueue()
    // A retry reuses the same queue ID and can even rejoin the same batch.
    // A menu or confirmation in another window belongs to the original request.
    private var retries: [UUID: UUID] = [:]
    private var bindings: [UUID: ExportQueueFiles] = [:]
    /// The export going on (progress, time left, paused in the background…); nil between exports.
    @Published private(set) var job: ExportJob?

    @Published private(set) var persistenceWarning: String?
    // Remember why Studio paused, even after the device reclaims the
    // process. Never display an arbitrary error string from queue metadata.
    private enum PauseReason: String {
        case folders, storage, saving

        var message: String {
            switch self {
            case .folders: return "Check storage and move any file named Exports out of the Studio folder in Files, then resume."
            case .storage: return "Storage ran out. Free up space, then resume the queue."
            case .saving: return "Couldn’t record the export. Check storage, then resume the queue."
            }
        }
    }

    @Published private var pauseReason: PauseReason?
    var destinationWarning: String? { pauseReason?.message }
    let store: ProjectStore
    /// Where the queue's file is kept.
    let folder: URL
    /// Where the finished files go.
    let outputFolder: URL
    let background: ExportBackgroundTime

    private let applicationState: @MainActor () -> UIApplication.State
    private let launch: @MainActor (EditorModel, ExportSettings, URL) -> ExportJob
    private var loaded = false
    private var unreadableQueue = false
    private var preparingReviews = false
    private var runningID: UUID?
    private var runningWork: ExportQueueArchive.Work?
    private var runningModel: EditorModel?
    private var watching: Set<AnyCancellable> = []
    /// Kept for the runner's life (the app's one lives as long as the app; the blocks hold it weakly).
    private var observers: [NSObjectProtocol] = []
    /// A renderer error while in the background may be a system interruption.
    private var leftDuringExport = false
    /// The system ended the continued-processing task: the running export is stopped and starts again later.
    private var stoppedBySystem = false
    /// The last tap that started or resumed the queue (for the continued-processing task, which needs one).
    private var userStarted = false

    init(store: ProjectStore, folder: URL, outputFolder: URL,
         applicationState: @escaping @MainActor () -> UIApplication.State = { UIApplication.shared.applicationState },
         launch: @escaping @MainActor (EditorModel, ExportSettings, URL) -> ExportJob = { $0.export(settings: $1, to: $2) }) {
        self.applicationState = applicationState
        self.launch = launch
        self.store = store
        self.folder = folder
        self.outputFolder = outputFolder
        background = ExportBackgroundTime()
        background.onExpired = { [weak self] in self?.systemStopped() }
        background.onGPUChange = { [weak self] allowed in self?.job?.rendersInBackground = allowed }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.leftDuringExport = false
                if self.canRetrySave { self.retrySave() } else { self.pump() }
            }
        })
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.runningID != nil else { return }
                self.leftDuringExport = true
            }
        })
    }

    // MARK: Reading the queue

    /// Reads the saved queue once and starts what is waiting (called at launch; safe to call again).
    func startIfNeeded() {
        guard !loaded else { return }
        loadQueue()
        pump()
    }

    private func loadQueue() {
        guard !loaded else { return }
        loaded = true
        store.exportSources.deferCleanup()
        do {
            let data = try Data(contentsOf: queueFile)
            let archive = try ExportQueueArchive.decode(data)
            var saved = archive.queue
            bindings = archive.files
            // Older versions could persist the previous successful filename while retrying. Never
            // remove a published file on recovery. Only our private, ID-based work files are disposable.
            let hasStaging = isDirectory(renderingFolder)
            if let work = archive.removedWork, saved.item(work.id) == nil { discard(work) }
            for item in saved.items {
                let stage = renderingFolder.appendingPathComponent(ExportQueueArchive.Work(item).name)
                let privateFile = hasStaging ? MediaFileIdentity.readOnWorker(stage) : nil
                if let intent = bindings[item.id]?.publishing {
                    bindings[item.id]?.publishing = nil
                    if item.status == .running {
                        recoverPublication(intent, for: item.id, staged: privateFile, in: &saved)
                    }
                    if privateFile?.renderToken != intent.token { continue }
                }
                if privateFile != nil { _ = unlink(stage.path) }
            }
            saved.recoverAfterLaunch()
            // Upgrade older pending snapshots now, even when paused. They have
            // no evidence of what existed before their first launch here.
            for item in saved.waiting where bindings[item.id] == nil {
                guard let snapshot = item.snapshot else { continue }
                bindings[item.id] = try? ExportQueueFiles(project: snapshot, settings: item.settings,
                                                         folder: store.mediaFolder(item.projectID))
            }
            // If the first rewrite fails, the previous queue is still on disk.
            store.exportSources.saved(saved, rendering: nil)
            queue = saved
            if saved.isPaused, saved.hasPending {
                pauseReason = archive.pauseReason.flatMap(PauseReason.init(rawValue:))
            }
            save()
        } catch CocoaError.fileReadNoSuchFile {
            store.exportSources.saved(queue, rendering: nil)
            return
        } catch {
            unreadableQueue = true
            persistenceWarning = "Couldn’t open the saved queue. It has been preserved. Reopen Studio to try again."
        }
    }

    /// A crash or failed queue write can follow a successful move into Files.
    /// A rename can change ctime. Never relax identity checks to guess ownership.
    private func recoverPublication(_ intent: ExportQueueFiles.Publication, for id: UUID,
                                    staged: MediaFileIdentity?, in saved: inout ExportQueue) {
        if staged?.renderToken == intent.token { return } // not moved, normal restart
        let name = intent.name
        let safe = Self.validOutputName(name)
        if safe, isDirectory(outputFolder),
           MediaFileIdentity.readOnWorker(outputFolder.appendingPathComponent(name, isDirectory: false))?.renderToken == intent.token {
            bindings[id]?.published = intent.token
            saved.setOutputName(id, name)
            saved.finish(id, fileName: name)
        } else {
            let target = safe ? " for “\(name)”" : ""
            saved.fail(id, message: "Saving was interrupted. Check Files › Exports\(target) before queuing again.")
        }
    }

    // MARK: What the screens call (through EditorModel+ExportQueue.swift)

    /// Queues an export of a project as it is now. Throws `ExportSettingsError` when it can't be exported.
    @discardableResult
    func add(project: Project, settings: ExportSettings, title: String, presetID: String? = nil,
             openedRevision: ((MediaItem) -> MediaFileIdentity?)? = nil) throws -> ExportQueueItem {
        startIfNeeded()
        if unreadableQueue { throw ExportError.failed(persistenceWarning ?? "Couldn’t open the saved queue.") }
        let item = try ExportQueueItem(project: project, settings: settings, title: title, presetID: presetID)
        let files = try ExportQueueFiles(project: project, settings: settings, folder: store.mediaFolder(project.id),
                                         openedRevision: openedRevision)
        try files.checkReviews(store.recordingReviews(project.id), project: project, settings: settings)
        bindings[item.id] = files
        queue.add(item)
        save()
        if store === ProjectStore.shared { Task { await ExportNotifications.askIfNeeded() } }
        userStarted = true
        pump()
        return item
    }

    struct Action: Hashable {
        fileprivate let id: UUID
        fileprivate let retry: UUID?
        fileprivate let pending: Bool
        let label: String
    }

    func action(for item: ExportQueueItem) -> Action {
        Action(id: item.id, retry: retries[item.id], pending: item.status.isPending,
               label: item.projectName + " · " + item.title)
    }

    func cancel(_ target: Action) {
        guard target.pending, let item = queue.item(target.id), action(for: item) == target else { return }
        cancel(target.id)
    }

    func remove(_ target: Action) {
        guard !target.pending, let item = queue.item(target.id), action(for: item) == target else { return }
        remove(target.id)
    }

    func retry(_ target: Action) {
        guard !target.pending, let item = queue.item(target.id), action(for: item) == target else { return }
        retry(target.id)
    }

    /// Stops a running export or takes a waiting one out of line (it stays in the list as cancelled).
    func cancel(_ id: UUID) {
        let wasRunning = runningID == id
        queue.cancel(id)
        if !queue.hasPending { pauseReason = nil }
        save()
        if wasRunning { job?.cancel() }
    }

    /// Takes an export out of the list (a running one is cancelled first). `deleteFile`: also deletes its finished
    /// file from the Exports folder.
    func remove(_ id: UUID, deleteFile: Bool = false) {
        guard let item = queue.item(id) else { return }
        if runningID == id {
            cancel(id)
        }
        if deleteFile, let file = fileURL(for: item) { _ = unlink(file.path) }
        queue.remove(id)
        retries[id] = nil
        if !queue.hasPending { pauseReason = nil }
        save()
    }

    /// Takes every finished, failed and cancelled export out of the list (their files stay).
    func removeDone(_ reviewed: Set<Action>? = nil) {
        let done = queue.items.filter { $0.status.isDone && reviewed?.contains(action(for: $0)) != false }
        let ids = Set(done.map(\.id))
        queue.items.removeAll { ids.contains($0.id) }
        for id in ids { retries[id] = nil }
        save()
    }

    /// Reorders as a list's drag does (SwiftUI `onMove`).
    func move(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        queue.move(fromOffsets: offsets, toOffset: destination)
        save()
    }

    /// Puts a failed, cancelled or finished export back in line.
    func retry(_ id: UUID) {
        guard queue.item(id)?.status.isDone == true else { return }
        retries[id] = UUID()
        queue.retry(id)
        if queue.item(id)?.status == .waiting { bindings[id]?.published = nil }
        save()
        userStarted = true
        pump()
    }

    /// Nothing new starts while paused (a running export finishes).
    func pause() {
        loadQueue()
        queue.isPaused = true
        save()
    }

    func resume() {
        loadQueue()
        queue.isPaused = false
        pauseReason = nil
        save()
        userStarted = true
        pump()
    }

    /// Only retry writes from a queue that was successfully loaded. An unreadable
    /// file may contain newer jobs and must never be replaced by the empty list.
    var canRetrySave: Bool { persistenceWarning != nil && !unreadableQueue }

    func retrySave() {
        guard canRetrySave, save() else { return }
        pump()
    }

    /// The finished file of an export, if it is still there.
    func fileURL(for item: ExportQueueItem) -> URL? { publishedFile(for: item)?.url }

    private static func validOutputName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.unicodeScalars.contains("/")
            && !name.unicodeScalars.contains("\0") && name.rangeOfCharacter(from: .newlines) == nil
    }

    func publishedFile(for item: ExportQueueItem) -> PublishedFile? {
        guard case .finished(let name) = item.status, Self.validOutputName(name), isDirectory(outputFolder) else { return nil }
        let url = outputFolder.appendingPathComponent(name, isDirectory: false)
        // Legacy rows have no proof of ownership. Their movies remain accessible
        // in Files, but must never share or delete an unrelated replacement.
        guard queue.item(item.id)?.status == item.status, let saved = bindings[item.id]?.published,
              MediaFileIdentity.readOnWorker(url)?.renderToken == saved else { return nil }
        return PublishedFile(url: url, token: saved)
    }

    /// 0…1 over the exports queued together.
    var overallProgress: Double { queue.overallProgress }

    // MARK: Running

    /// A background restart without GPU permission would spend another attempt
    /// before the first frame can render. Becoming active pumps the queue again.
    private func pump(prepared: UUID? = nil) {
        guard loaded, !preparingReviews, runningID == nil else { return }
        guard persistenceWarning == nil else { background.end(success: false); return }
        guard !queue.hasPending || applicationState() != .background || background.allowsGPU else {
            background.end(success: false)
            return
        }
        // Both folders serve the whole batch. A file named “Exports” in Files must
        // not cost every job a full render, a discarded movie and a failed attempt.
        if queue.hasPending {
            do {
                try prepareDirectory(outputFolder)
                try prepareDirectory(renderingFolder)
                if !queue.isPaused { pauseReason = nil }
            } catch {
                queue.isPaused = true
                pauseReason = .folders
                save()
                background.end(success: false)
                return
            }
        }
        guard let item = queue.next else {
            background.end(success: destinationWarning == nil)
            return
        }
        let reviews = store.recordingReviews(item.projectID)
        if prepared != item.projectID, reviews.needsPreparation {
            // Nothing has started yet. Respect a pause, cancellation, new
            // queue head or background transition while the worker reads.
            preparingReviews = true
            Task { @MainActor [weak self] in
                await reviews.prepareIfNeeded()
                self?.preparingReviews = false
                self?.pump(prepared: item.projectID)
            }
            return
        }
        run(item)
    }

    private func run(_ item: ExportQueueItem) {
        let waiting = queue
        let work = ExportQueueArchive.Work(item)
        queue.start(item.id)
        queue.setOutputName(item.id, work.name)
        guard save() else {
            queue = waiting
            background.end(success: false)
            return
        }
        runningID = item.id
        leftDuringExport = applicationState() == .background
        stoppedBySystem = false
        let position = (queue.currentBatch.firstIndex { $0.id == item.id } ?? 0) + 1
        let subtitle = "\(item.title) · \(position) of \(queue.currentBatch.count)"
        background.begin(title: "Exporting \(item.projectName)", subtitle: subtitle, userInitiated: userStarted)
        userStarted = false

        guard let project = item.snapshot ?? (try? store.open(item.projectID)) else {
            finishRun(item.id, failure: "The project “\(item.projectName)” isn't on this device any more.")
            return
        }
        guard store.contains(item.projectID) else {
            // Its media went with it.
            finishRun(item.id, failure: "The project “\(item.projectName)” was deleted.")
            return
        }
        let folder = store.mediaFolder(item.projectID)
        if bindings[item.id] == nil {
            // A legacy retry or a queue saved without snapshots can first
            // bind here. Keep that binding across passes and interruptions.
            do {
                bindings[item.id] = try ExportQueueFiles(project: project, settings: item.settings, folder: folder)
            } catch {
                return finishRun(item.id, failure: ExportError.message(for: error))
            }
            guard save() else { return finishRun(item.id, failure: persistenceWarning) }
        }
        if let problem = bindings[item.id]?.problem(in: folder) {
            return finishRun(item.id, failure: problem)
        }
        do {
            try bindings[item.id]?.checkReviews(store.recordingReviews(project.id), project: project, settings: item.settings)
        } catch {
            return finishRun(item.id, failure: ExportError.message(for: error))
        }
        let url = renderingFolder.appendingPathComponent(work.name, isDirectory: false)
        guard isDirectory(renderingFolder), (try? Self.vacant(url)) == true else {
            return finishRun(item.id, failure: "The temporary export location is in use. Try again after reopening Studio.")
        }
        let model = EditorModel(project: project, store: store, exportOnly: true)
        runningWork = work
        runningModel = model
        let job = launch(model, item.settings, url)
        job.rendersInBackground = background.allowsGPU
        self.job = job
        watching = []
        job.$progress.removeDuplicates().sink { [weak self] value in
            guard let self, self.runningID == item.id else { return }
            // Every half percent is enough for the list and the system's progress display.
            if abs((self.queue.item(item.id)?.progress ?? 0) - value) >= 0.005 || value >= 1 {
                self.queue.setProgress(item.id, value)
                self.background.update(progress: self.queue.overallProgress, title: "Exporting \(item.projectName)",
                                       subtitle: subtitle)
            }
        }.store(in: &watching)

        Task { @MainActor in
            do {
                let file = try await job.finished()
                self.finished(item.id, file: file)
            } catch is CancellationError {
                self.finishRun(item.id, failure: nil)
            } catch {
                self.failed(item.id, error: error, message: job.state.failureMessage,
                            suspended: self.leftDuringExport || job.wasInterruptedInBackground)
            }
        }
    }

    private func finished(_ id: UUID, file: URL) {
        // The user can cancel, remove, or immediately retry between writer completion and this callback.
        guard let item = queue.item(id), item.status == .running, !stoppedBySystem else {
            return finishRun(id, failure: nil)
        }
        if let problem = bindings[id]?.problem(in: store.mediaFolder(item.projectID)) {
            return finishRun(id, failure: problem)
        }
        guard let work = runningWork, work.id == id,
              file == renderingFolder.appendingPathComponent(work.name, isDirectory: false),
              let identity = MediaFileIdentity.readOnWorker(file), identity.byteCount > 0, bindings[id] != nil else {
            return finishRun(id, failure: "Couldn’t verify the finished export.")
        }
        let bytes = identity.byteCount
        // A size target the encoder overshot: a second pass with a corrected budget, the first file dropped.
        if item.settings.sizeTarget != nil, queue.needsSecondPass(id, actualBytes: bytes) {
            endRun()
            return
        }
        do {
            // Keep the descriptor through the rename. A replacement in Files
            // must never become the movie identified by this queue item.
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            try prepareDirectory(outputFolder)
            var next = 1
            var races = 0
            while true {
                let destination = try freshOutputURL(for: item, next: &next)
                let name = destination.lastPathComponent
                bindings[id]?.publishing = .init(name: name, token: identity.renderToken)
                guard save() else {
                    bindings[id]?.publishing = nil
                    return pauseForStorage(id, reason: .saving)
                }
                defer { bindings[id]?.publishing = nil }
                guard MediaFileIdentity.readOnWorker(handle) == identity,
                      MediaFileIdentity.readOnWorker(file) == identity, isDirectory(outputFolder) else {
                    throw ExportError.failed("The export or its destination changed while saving.")
                }
                // Another window or Files can claim this name after the queue
                // save. Never replace its entry or expose a cross-volume copy.
                guard try Self.publish(file, to: destination) else {
                    races += 1
                    guard races < 8 else {
                        throw ExportError.failed("Files is changing the Exports folder. Try again after it finishes.")
                    }
                    continue
                }
                runningWork = nil
                guard let published = Self.publishedIdentity(identity, handle: handle, at: destination) else {
                    throw ExportError.failed("The saved movie moved or changed. Check Files › Exports before queuing again.")
                }
                bindings[id]?.published = published.renderToken
                queue.setOutputName(id, name)
                queue.finish(id, fileName: name)
                break
            }
        } catch {
            return failed(id, error: error)
        }
        ExportNotifications.post(title: "Export finished", body: "\(item.projectName): \(item.title) is ready in Files › Destinova Studio › Exports.",
                                 id: id.uuidString)
        endRun()
    }

    private func failed(_ id: UUID, error: Error, message: String? = nil, suspended: Bool = false) {
        guard queue.item(id)?.status == .running, !stoppedBySystem else { return finishRun(id, failure: nil) }
        if ExportError.isStorageFull(error) {
            return pauseForStorage(id, reason: .storage)
        }
        finishRun(id, failure: message ?? ExportError.message(for: error),
                  interrupted: suspended && ExportError.canRestartAfterSuspension(error))
    }

    private func pauseForStorage(_ id: UUID, reason: PauseReason) {
        guard let index = queue.items.firstIndex(where: { $0.id == id }) else { return endRun() }
        // Keep this snapshot (including any corrected size pass) and every
        // following job waiting, with their source files held for Resume.
        queue.items[index].status = .waiting
        queue.items[index].progress = 0
        queue.items[index].attempts = max(0, queue.items[index].attempts - 1)
        queue.isPaused = true
        pauseReason = reason
        ExportNotifications.post(title: "Export queue paused", body: reason.message, id: id.uuidString)
        endRun()
    }

    /// The export ended without a file: cancelled (`failure` nil), failed, or interrupted by the system.
    private func finishRun(_ id: UUID, failure: String?, interrupted: Bool = false) {
        if let item = queue.item(id), item.status == .running {
            if stoppedBySystem || (interrupted && failure != nil) {
                // Starts again from the beginning (or fails after too many tries); its partial file goes.
                queue.interrupt(id)
            } else if let failure {
                queue.fail(id, message: failure)
                ExportNotifications.post(title: "Export failed", body: "\(item.projectName): \(failure)", id: id.uuidString)
            } else {
                // Cancelled from outside the queue (the job itself): counts as the user's cancel.
                queue.cancel(id)
            }
        }
        endRun()
    }

    private func endRun() {
        if let runningWork { discard(runningWork) }
        runningWork = nil
        watching = []
        job = nil
        runningModel?.release()
        runningModel = nil
        runningID = nil
        stoppedBySystem = false
        save()
        // A whole batch can reference a deleted project. Yield between synchronous
        // failures instead of recursively running the rest on the main stack.
        Task { @MainActor [weak self] in self?.pump() }
    }

    /// The system ended the background time it gave: the export stops now and starts again when the app is back.
    private func systemStopped() {
        guard runningID != nil else { return }
        stoppedBySystem = true
        job?.cancel()
    }

    // MARK: Files

    private var queueFile: URL { folder.appendingPathComponent("queue.json", isDirectory: false) }

    @discardableResult
    private func save() -> Bool {
        guard loaded, !unreadableQueue else { return false }
        store.exportSources.deferCleanup(queue: queue, rendering: runningModel?.rootProject)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let ids = Set(queue.items.map(\.id))
            bindings = bindings.filter { ids.contains($0.key) }
            let removed = runningWork.flatMap { ids.contains($0.id) ? nil : $0 }
            let archive = ExportQueueArchive(queue: queue, files: bindings, removedWork: removed,
                                             pauseReason: pauseReason?.rawValue)
            try archive.data().write(to: queueFile, options: .atomic)
            store.exportSources.saved(queue, rendering: runningModel?.rootProject)
            if persistenceWarning != nil {
                persistenceWarning = nil
                // A move, cancel or history cleanup can also be the first write
                // that succeeds. Don't leave other waiting jobs stranded.
                Task { @MainActor [weak self] in self?.pump() }
            }
            return true
        } catch {
            persistenceWarning = "Couldn’t save the queue. Keep Studio open and check available storage."
            return false
        }
    }

    private var renderingFolder: URL { folder.appendingPathComponent("Rendering", isDirectory: true) }

    private func isDirectory(_ url: URL) -> Bool {
        // Do not follow a replacement symlink when cleaning up or publishing.
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attributes?[.type] as? FileAttributeType == .typeDirectory
    }

    private func prepareDirectory(_ url: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: url, withIntermediateDirectories: true)
        guard isDirectory(url), files.isWritableFile(atPath: url.path) else {
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    private func discard(_ work: ExportQueueArchive.Work) {
        let file = renderingFolder.appendingPathComponent(work.name, isDirectory: false)
        guard isDirectory(renderingFolder), MediaFileIdentity.readOnWorker(file) != nil else { return }
        _ = unlink(file.path)
    }

    /// Unlike fileExists, lstat sees a name taken by a dangling link.
    private static func vacant(_ file: URL) throws -> Bool {
        var info = stat()
        if lstat(file.path, &info) == 0 { return false }
        let code = errno
        if code == ENOENT { return true }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    /// The descriptor follows the inode. A writer in Files can edit that
    /// same inode immediately after the move, before we read its new ctime.
    static func publishedIdentity(_ before: MediaFileIdentity, handle: FileHandle, at destination: URL) -> MediaFileIdentity? {
        guard let after = MediaFileIdentity.readOnWorker(handle), before.matchesAfterRename(after),
              MediaFileIdentity.readOnWorker(destination) == after else { return nil }
        return after
    }

    /// False if another file won the race. The caller still owns the render.
    static func publish(_ file: URL, to destination: URL) throws -> Bool {
        if renamex_np(file.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return true }
        let code = errno
        if code == EEXIST { return false }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    /// "<project> - <title>.mp4" in the Exports folder, numbered when taken.
    private func freshOutputURL(for item: ExportQueueItem, next: inout Int) throws -> URL {
        let ext = item.settings.effectiveFileType.fileExtension
        let stem = EditorModel.fileName(for: "\(item.projectName) - \(item.title)")
        let reserved = Set(queue.items.compactMap { entry -> String? in
            guard case .finished(let name) = entry.status else { return nil }
            return name.lowercased()
        })
        while true {
            let name = (next == 1 ? stem : "\(stem) \(next)") + "." + ext
            next += 1
            if reserved.contains(name.lowercased()) { continue }
            let url = outputFolder.appendingPathComponent(name, isDirectory: false)
            if try Self.vacant(url) { return url }
        }
    }

    private static var applicationSupport: URL {
        (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil,
                                      create: true)) ?? FileManager.default.temporaryDirectory
    }
}

private extension ExportJob.State {
    var failureMessage: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}
