import Combine
import EditorCore
import Foundation
import UIKit

/// Runs the export queue (EditorCore's ExportQueue): one export at a time, each from the snapshot of its project
/// taken when it was queued, into the Exports folder (Documents/Exports, which the Files app shows). The queue is
/// saved after every change and read back at the next launch, where an export the app was ended in the middle of
/// starts again from the beginning. Keeps going in the background as long as iOS allows (ExportBackgroundTime.swift)
/// and says when an export is done with a notification when the app isn't in front.
/// Docs: docs/effects-and-keyframes.md, "Export".
@MainActor
final class ExportQueueRunner: ObservableObject {
    /// The app's queue, for the projects on the device.
    static let shared = ExportQueueRunner(store: .shared,
                                          folder: ExportQueueRunner.applicationSupport.appendingPathComponent("ExportQueue", isDirectory: true),
                                          outputFolder: ProjectStore.documents.appendingPathComponent("Exports", isDirectory: true))

    @Published private(set) var queue = ExportQueue()
    /// The export going on (progress, time left, paused in the background…); nil between exports.
    @Published private(set) var job: ExportJob?

    @Published private(set) var persistenceWarning: String?
    let store: ProjectStore
    /// Where the queue's file is kept.
    let folder: URL
    /// Where the finished files go.
    let outputFolder: URL
    let background: ExportBackgroundTime

    private var loaded = false
    private var runningID: UUID?
    private var runningModel: EditorModel?
    private var watching: Set<AnyCancellable> = []
    /// Kept for the runner's life (the app's one lives as long as the app; the blocks hold it weakly).
    private var observers: [NSObjectProtocol] = []
    /// The app went to the background while the running export was going on: a failure then is an interruption.
    private var leftDuringExport = false
    /// The system ended the continued-processing task: the running export is stopped and starts again later.
    private var stoppedBySystem = false
    /// The last tap that started or resumed the queue (for the continued-processing task, which needs one).
    private var userStarted = false

    init(store: ProjectStore, folder: URL, outputFolder: URL) {
        self.store = store
        self.folder = folder
        self.outputFolder = outputFolder
        background = ExportBackgroundTime()
        background.onExpired = { [weak self] in self?.systemStopped() }
        background.onGPUChange = { [weak self] allowed in self?.job?.rendersInBackground = allowed }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pump() }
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
        loaded = true
        if let data = try? Data(contentsOf: queueFile), var saved = try? ExportQueue.decode(data) {
            // Whatever was running when the app ended starts again from the beginning; its half-written file goes.
            for item in saved.items where item.status == .running { removeFile(for: item) }
            saved.recoverAfterLaunch()
            queue = saved
            save()
        }
        pump()
    }

    // MARK: What the screens call (through EditorModel+ExportQueue.swift)

    /// Queues an export of a project as it is now. Throws `ExportSettingsError` when it can't be exported.
    @discardableResult
    func add(project: Project, settings: ExportSettings, title: String, presetID: String? = nil) throws -> ExportQueueItem {
        startIfNeeded()
        let item = try ExportQueueItem(project: project, settings: settings, title: title, presetID: presetID)
        queue.add(item)
        save()
        if store === ProjectStore.shared { Task { await ExportNotifications.askIfNeeded() } }
        userStarted = true
        pump()
        return item
    }

    /// Stops a running export or takes a waiting one out of line (it stays in the list as cancelled).
    func cancel(_ id: UUID) {
        let wasRunning = runningID == id
        queue.cancel(id)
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
        if deleteFile { removeFile(for: item) }
        // A running one is taken out once it has stopped (`finishRun`).
        if !queue.remove(id) { pendingRemovals.insert(id) }
        save()
    }

    private var pendingRemovals: Set<UUID> = []

    /// Takes every finished, failed and cancelled export out of the list (their files stay).
    func removeDone() {
        queue.removeDone()
        save()
    }

    /// Reorders as a list's drag does (SwiftUI `onMove`).
    func move(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        queue.move(fromOffsets: offsets, toOffset: destination)
        save()
    }

    /// Puts a failed, cancelled or finished export back in line.
    func retry(_ id: UUID) {
        queue.retry(id)
        save()
        userStarted = true
        pump()
    }

    /// Nothing new starts while paused (a running export finishes).
    func pause() {
        queue.isPaused = true
        save()
    }

    func resume() {
        queue.isPaused = false
        save()
        userStarted = true
        pump()
    }

    /// The finished file of an export, if it is still there.
    func fileURL(for item: ExportQueueItem) -> URL? {
        guard case .finished(let name) = item.status else { return nil }
        let url = outputFolder.appendingPathComponent(name, isDirectory: false)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 0…1 over the exports queued together.
    var overallProgress: Double { queue.overallProgress }

    // MARK: Running

    /// Starts the next export when nothing runs. In the background too: it opens its media and then waits, paused,
    /// unless the system lets the app draw there (`ExportJob.rendersInBackground`).
    private func pump() {
        guard loaded, runningID == nil else { return }
        guard let item = queue.next else {
            background.end(success: true)
            return
        }
        run(item)
    }

    private func run(_ item: ExportQueueItem) {
        queue.start(item.id)
        save()
        runningID = item.id
        leftDuringExport = UIApplication.shared.applicationState == .background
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
        let url: URL
        do {
            url = try freshOutputURL(for: item)
        } catch {
            finishRun(item.id, failure: ExportError.message(for: error))
            return
        }
        let model = EditorModel(project: project, store: store, exportOnly: true)
        runningModel = model
        let job = model.export(settings: item.settings, to: url)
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
                self.finishRun(item.id, failure: job.state.failureMessage ?? ExportError.message(for: error),
                               interrupted: self.leftDuringExport || job.wasInterruptedInBackground)
            }
        }
    }

    private func finished(_ id: UUID, file: URL) {
        guard let item = queue.item(id) else { return finishRun(id, failure: nil) }
        let bytes = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        // A size target the encoder overshot: a second pass with a corrected budget, the first file dropped.
        if item.settings.sizeTarget != nil, queue.needsSecondPass(id, actualBytes: bytes) {
            try? FileManager.default.removeItem(at: file)
            endRun()
            return
        }
        queue.finish(id, fileName: file.lastPathComponent)
        ExportNotifications.post(title: "Export finished", body: "\(item.projectName): \(item.title) is ready in Files › Destinova Studio › Exports.",
                                 id: id.uuidString)
        endRun()
    }

    /// The export ended without a file: cancelled (`failure` nil), failed, or interrupted by the system.
    private func finishRun(_ id: UUID, failure: String?, interrupted: Bool = false) {
        if let item = queue.item(id), item.status == .running {
            if stoppedBySystem || (interrupted && failure != nil) {
                // Starts again from the beginning (or fails after too many tries); its partial file goes.
                removeFile(for: item)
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
        if let id = runningID, pendingRemovals.remove(id) != nil { queue.remove(id) }
        watching = []
        job = nil
        runningModel?.release()
        runningModel = nil
        runningID = nil
        stoppedBySystem = false
        save()
        pump()
    }

    /// The system ended the background time it gave: the export stops now and starts again when the app is back.
    private func systemStopped() {
        guard runningID != nil else { return }
        stoppedBySystem = true
        job?.cancel()
    }

    // MARK: Files

    private var queueFile: URL { folder.appendingPathComponent("queue.json", isDirectory: false) }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try ExportQueue.encode(queue).write(to: queueFile, options: .atomic)
            if persistenceWarning != nil { persistenceWarning = nil }
        } catch {
            persistenceWarning = "Couldn’t save the queue. Keep Studio open and check available storage."
        }
    }

    /// "<project> - <title>.mp4" in the Exports folder, numbered when taken.
    private func freshOutputURL(for item: ExportQueueItem) throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: outputFolder, withIntermediateDirectories: true)
        let ext = item.settings.effectiveFileType.fileExtension
        let stem = EditorModel.fileName(for: "\(item.projectName) - \(item.title)")
        var url = outputFolder.appendingPathComponent(stem).appendingPathExtension(ext)
        var n = 2
        while files.fileExists(atPath: url.path) {
            url = outputFolder.appendingPathComponent("\(stem) \(n)").appendingPathExtension(ext)
            n += 1
        }
        // Remembered before it is written, so a half-written file can be found and removed after a crash.
        queue.setOutputName(item.id, url.lastPathComponent)
        return url
    }

    private func removeFile(for item: ExportQueueItem) {
        let name: String?
        if case .finished(let finished) = item.status { name = finished } else { name = item.outputName }
        guard let name, !name.isEmpty else { return }
        try? FileManager.default.removeItem(at: outputFolder.appendingPathComponent(name, isDirectory: false))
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
