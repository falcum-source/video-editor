import AVFoundation
import Combine
import EditorCore
import Photos
import UIKit

/// Why an export failed or can't be saved, in words for the user.
enum ExportError: LocalizedError {
    case notEnoughSpace(needed: Int64, free: Int64)
    case codecNotSupported(ExportCodec)
    case interruptedInBackground
    case notFinished
    case photosNeedVideo
    case photosDenied
    case photosCantTake
    case failed(String)

    var errorDescription: String? {
        let bytes = ByteCountFormatter()
        bytes.countStyle = .file
        switch self {
        case .notEnoughSpace(let needed, let free):
            return "Not enough free space: this export needs about \(bytes.string(fromByteCount: needed)) and "
                + "\(bytes.string(fromByteCount: free)) is free. Free up some space or choose a smaller size or bitrate."
        case .codecNotSupported(let codec):
            return "This iPhone or iPad can't write \(codec.title). Choose H.264 or HEVC."
        case .interruptedInBackground:
            return "The export stopped while Destinova Studio was in the background. Start it again and keep the app open until it is done."
        case .notFinished:
            return "The export isn't finished yet."
        case .photosNeedVideo:
            return "Only videos can be saved to Photos. Share the sound file instead."
        case .photosDenied:
            return "Destinova Studio may not add to your photo library. Allow it in Settings › Privacy › Photos."
        case .photosCantTake:
            return "Photos can't take this video on this device. Share it to Files instead, or export as H.264 or HEVC."
        case .failed(let message):
            return message
        }
    }

    /// The preflight, AVAssetWriter and final Files move can all report low
    /// storage differently. Only retry after the user has made room.
    static func isStorageFull(_ error: Error) -> Bool {
        if case ExportError.notEnoughSpace = error { return true }
        var cause: Error? = error
        if let failure = error as? ExportRenderer.Failure {
            switch failure {
            case .reading(let inner), .writing(let inner): cause = inner
            default: return false
            }
        }
        for _ in 0..<8 {
            guard let underlying = cause else { break }
            let ns = underlying as NSError
            if ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.fileWriteOutOfSpace.rawValue
                || ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOSPC)
                || ns.domain == AVFoundationErrorDomain && ns.code == AVError.Code.diskFull.rawValue { return true }
            cause = ns.userInfo[NSUnderlyingErrorKey] as? Error
        }
        return false
    }

    /// Leaving the app doesn't make an offline clip or an unsupported preset
    /// transient. Only the renderer can fail because its resources were suspended.
    static func canRestartAfterSuspension(_ error: Error) -> Bool {
        if case ExportError.interruptedInBackground = error { return true }
        guard let failure = error as? ExportRenderer.Failure, !isStorageFull(error) else { return false }
        switch failure {
        case .reading: return true
        case .writing(let cause):
            guard let ns = cause as NSError?, ns.domain == AVFoundationErrorDomain else { return true }
            return ns.code != AVError.Code.encoderNotFound.rawValue
        default: return false
        }
    }

    /// Any error from an export, as a sentence for the user.
    static func message(for error: Error, wasInBackground: Bool = false) -> String {
        if let known = error as? LocalizedError, let text = known.errorDescription,
           error is ExportError || error is ExportSettingsError || error is EditorModel.Failure {
            return text
        }
        if isStorageFull(error) {
            return "The device ran out of space while exporting. Free up some space and try again."
        }
        if let failure = error as? ExportRenderer.Failure {
            switch failure {
            case .noVideo: return "There is no picture on the timeline to export."
            case .noSound: return "There is no sound on the timeline to export."
            case .cannotAdd(let type):
                return type == .video
                    ? "This device can't write video with these settings. Try H.264, HEVC or a smaller size."
                    : "This device can't write sound with these settings. Try another sound setting."
            case .reading(let underlying):
                if wasInBackground { return ExportError.interruptedInBackground.errorDescription! }
                return "Drawing the timeline failed." + detail(underlying)
            case .writing(let underlying):
                if let av = underlying.map({ $0 as NSError }), av.domain == AVFoundationErrorDomain {
                    switch AVError.Code(rawValue: av.code) {
                    case .encoderNotFound?: return "This device has no encoder for these settings. Try H.264 or a smaller size."
                    case .encoderTemporarilyUnavailable?, .mediaServicesWereReset?:
                        return wasInBackground ? ExportError.interruptedInBackground.errorDescription!
                            : "The video encoder was busy or was reset. Try again."
                    default: break
                    }
                }
                if wasInBackground { return ExportError.interruptedInBackground.errorDescription! }
                return "Writing the file failed." + detail(underlying)
            }
        }
        return "The export failed." + detail(error)
    }

    private static func detail(_ error: Error?) -> String {
        guard let error else { return "" }
        let text = (error as NSError).localizedDescription
        return text.isEmpty ? "" : " (\(text))"
    }
}

/// One export: progress, time left, cancel, the file when done, and saving it to Photos. Made by
/// `EditorModel.export(settings:)` and `exportAudio(settings:)`; the screens observe it.
@MainActor
final class ExportJob: ObservableObject, Identifiable {
    /// `.animated`: a GIF, APNG or WebP (StillRenderer.swift), made without ExportRenderer.
    enum Kind { case video, audio, animated }

    enum State: Equatable {
        /// Opening the media and checking the settings and free space.
        case preparing
        case exporting
        case finished
        /// With a sentence for the user.
        case failed(String)
        case cancelled

        var isRunning: Bool { self == .preparing || self == .exporting }
    }

    /// What the job needs to render, worked out once the media is open.
    struct Prepared {
        let request: ExportRequest
        let estimatedBytes: Int64
    }

    let id = UUID()
    let kind: Kind
    @Published private(set) var state: State = .preparing
    /// 0…1.
    @Published private(set) var progress: Double = 0
    /// About how many seconds are left; nil until it can be told (the first few percent).
    @Published private(set) var secondsLeft: Double?
    /// About how large the file will be; known once the job is prepared.
    @Published private(set) var estimatedFileSize: Int64?
    /// The finished file. Keep the job alive when sharing a temporary export.
    @Published private(set) var outputURL: URL?
    @Published private(set) var savedToPhotos = false
    /// Paused while the app isn't in front (the graphics chip can't be used in the background).
    @Published private(set) var isPaused = false
    private(set) var error: Error?
    /// Keep drawing while the app is in the background instead of pausing: only while the system lets the app use
    /// the graphics chip there (a continued-processing task with GPU access, ExportBackgroundTime.swift). Set by the
    /// export queue; may change while the job runs.
    var rendersInBackground = false {
        didSet { if rendersInBackground, isPaused { setPaused(false) } }
    }
    /// The system took the background time back while this job was going on.
    var wasInterruptedInBackground: Bool { wasSuspended }

    /// The finished file for a share sheet (`ShareLink(item:)` or `UIActivityViewController`).
    var shareURL: URL? { state == .finished ? outputURL : nil }

    private var task: Task<Void, Never>?
    private var renderer: ExportRenderer?
    private var waiters: [CheckedContinuation<URL, Error>] = []
    private var cancelAsked = false
    private var started: TimeInterval = 0
    private var pausedSince: TimeInterval?
    private var pausedTotal: TimeInterval = 0
    private var background: UIBackgroundTaskIdentifier = .invalid
    private var observers: [NSObjectProtocol] = []
    /// The system took the background time back while the export was paused: a failure after it is explained so.
    private var wasSuspended = false

    init(kind: Kind) { self.kind = kind }

    var temporaryExport: TemporaryExport?

    func temporaryURL(for name: String, fileExtension: String) throws -> URL {
        let output = try TemporaryExport()
        temporaryExport = output
        return output.folder.appendingPathComponent(EditorModel.fileName(for: name), isDirectory: false)
            .appendingPathExtension(fileExtension)
    }

    /// Prepares (opening the media…) then renders. Called once, by whoever made the job.
    func start(_ prepare: @escaping @MainActor () async throws -> Prepared) {
        guard task == nil, state == .preparing else { return }
        task = Task { @MainActor in
            do {
                let prepared = try await prepare()
                if cancelAsked { throw CancellationError() }
                estimatedFileSize = prepared.estimatedBytes
                try ExportJob.checkSpace(prepared)
                let renderer = ExportRenderer(prepared.request)
                renderer.onProgress = { [weak self] value in
                    Task { @MainActor in self?.update(value) }
                }
                self.renderer = renderer
                beginBackgroundProtection(renderer)
                state = .exporting
                started = ProcessInfo.processInfo.systemUptime
                try await renderer.run()
                try await finish(prepared.request.url)
            } catch {
                end(error)
            }
        }
    }

    /// What a job that isn't a video or sound render needs (animated pictures): where the file goes, about how
    /// large it gets, and the work, which reports 0…1 and writes the file. Cancelling cancels its task.
    struct PreparedWork {
        let url: URL
        let estimatedBytes: Int64
        let run: @MainActor (_ progress: @escaping @Sendable (Double) -> Void) async throws -> Void
    }

    /// `start` for such work. Called once, by whoever made the job.
    func start(work prepare: @escaping @MainActor () async throws -> PreparedWork) {
        guard task == nil, state == .preparing else { return }
        task = Task { @MainActor in
            do {
                let prepared = try await prepare()
                if cancelAsked { throw CancellationError() }
                estimatedFileSize = prepared.estimatedBytes
                try ExportJob.checkSpace(url: prepared.url, estimate: prepared.estimatedBytes)
                state = .exporting
                started = ProcessInfo.processInfo.systemUptime
                try await prepared.run { [weak self] value in
                    Task { @MainActor in self?.update(value) }
                }
                try await finish(prepared.url)
            } catch {
                end(error)
            }
        }
    }

    /// Ends a job that was never started with an error (another export is going on…).
    func fail(_ error: Error) {
        guard task == nil, state == .preparing else { return }
        end(error)
    }

    /// Stops the export and removes its unfinished file.
    func cancel() {
        guard state.isRunning else { return }
        cancelAsked = true
        renderer?.cancel()
        task?.cancel()
    }

    /// Waits for the end: the file, or the error (`CancellationError` when cancelled).
    func finished() async throws -> URL {
        switch state {
        case .finished: if let outputURL { return outputURL }; throw ExportError.notFinished
        case .cancelled: throw CancellationError()
        case .failed(let message): throw error ?? ExportError.failed(message)
        case .preparing, .exporting:
            return try await withCheckedThrowingContinuation { waiters.append($0) }
        }
    }

    /// Adds the finished video to the photo library (asks for add-only access the first time).
    func saveToPhotos() async throws {
        guard state == .finished, let url = outputURL else { throw ExportError.notFinished }
        guard kind != .audio else { throw ExportError.photosNeedVideo }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw ExportError.photosDenied }
        // Authorization may have suspended the app after the sheet checked the file.
        if let temporaryExport, await temporaryExport.verified(url) == nil {
            throw ExportError.failed("This temporary file is no longer available. Export again to save a copy.")
        }
        if kind == .video {
            guard UIVideoAtPathIsCompatibleWithSavedPhotosAlbum(url.path) else { throw ExportError.photosCantTake }
        }
        // A GIF or other animated picture goes in as a photo.
        let resource: PHAssetResourceType = kind == .animated ? .photo : .video
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let options = PHAssetResourceCreationOptions()
                // A copy: the file stays for sharing.
                options.shouldMoveFile = false
                PHAssetCreationRequest.forAsset().addResource(with: resource, fileURL: url, options: options)
            }
        } catch {
            throw ExportError.failed("Saving to Photos failed. \((error as NSError).localizedDescription)")
        }
        savedToPhotos = true
    }

    // MARK: Inside

    private func update(_ value: Double) {
        guard state == .exporting else { return }
        let value = min(1, max(progress, value))
        progress = value
        let now = ProcessInfo.processInfo.systemUptime
        let active = now - started - pausedTotal - (pausedSince.map { now - $0 } ?? 0)
        guard value >= 0.02, active > 1 else { return }
        let left = active * (1 - value) / value
        // Smoothed, so the number doesn't jump with every slow or fast frame.
        secondsLeft = secondsLeft.map { $0 * 0.8 + left * 0.2 } ?? left
    }

    private func finish(_ url: URL) async throws {
        endBackgroundProtection()
        // Release the composition, reader and writer while the last export stays available.
        renderer = nil
        if let temporaryExport, await temporaryExport.verified(url, finishing: true) == nil {
            throw ExportError.failed("Couldn’t verify the finished export. Export again to save a copy.")
        }
        // The temporary owner or the queue cleans its own work after cancellation.
        if cancelAsked || Task.isCancelled { throw CancellationError() }
        outputURL = url
        progress = 1
        secondsLeft = 0
        state = .finished
        let waiting = waiters; waiters = []
        waiting.forEach { $0.resume(returning: url) }
    }

    private func end(_ error: Error) {
        endBackgroundProtection()
        renderer = nil
        temporaryExport = nil
        let cancelled = cancelAsked || error is CancellationError
        if cancelled {
            state = .cancelled
        } else {
            self.error = error
            state = .failed(ExportError.message(for: error, wasInBackground: wasSuspended))
        }
        secondsLeft = nil
        let waiting = waiters; waiters = []
        waiting.forEach { $0.resume(throwing: cancelled ? CancellationError() : error) }
    }

    private static func checkSpace(_ prepared: Prepared) throws {
        try checkSpace(url: prepared.request.url, estimate: prepared.estimatedBytes)
    }

    private static func checkSpace(url: URL, estimate: Int64) throws {
        let folder = url.deletingLastPathComponent()
        guard let free = ExportCapabilities.freeSpace(at: folder) else { return }
        let needed = ExportCapabilities.spaceNeeded(estimate: estimate)
        if free < needed { throw ExportError.notEnoughSpace(needed: needed, free: free) }
    }

    /// Keeps the app running for a short switch to another app (the system gives about half a minute), and pauses
    /// the drawing meanwhile: the graphics chip may not be used in the background.
    private func beginBackgroundProtection(_ renderer: ExportRenderer) {
        background = UIApplication.shared.beginBackgroundTask(withName: "Export") { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.wasSuspended = true
                self.endBackgroundTask()
            }
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.rendersInBackground else { return }
                self.setPaused(true)
            }
        })
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setPaused(false) }
        })
        if UIApplication.shared.applicationState != .active, !rendersInBackground { setPaused(true) }
    }

    private func setPaused(_ paused: Bool) {
        guard paused != isPaused else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if paused { pausedSince = now } else if let since = pausedSince { pausedTotal += now - since; pausedSince = nil }
        isPaused = paused
        renderer?.setPaused(paused)
    }

    private func endBackgroundProtection() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        if isPaused { setPaused(false) }
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }
}
