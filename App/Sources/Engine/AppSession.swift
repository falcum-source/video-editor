import Combine
import EditorCore
import Foundation
import UIKit

/// The app as a whole: the projects on the device (`store`) and the one open in the editor, if any (`current`).
/// The projects list shows when `current` is nil. Used from the main thread.
final class AppSession: ObservableObject {
    let store: ProjectStore
    /// A final transfer receipt belongs to this window, even after the sheet closes.
    @MainActor private(set) lazy var nearby = NearbyTransfer()
    /// The open project; nil while the projects list shows.
    @Published private(set) var current: EditorModel? {
        didSet { pendingOpen = nil }
    }
    private var pendingOpen: UUID?
    /// Projects whose file couldn't be read at launch, each with the newest saved version it can be brought back
    /// to (AppSession+Archive.swift: `recover`, `dismissRecovery`). Empty almost always.
    @Published var recoveries: [ProjectRecovery] = []

    private let defaults: UserDefaults
    private static let lastProjectKey = "session.lastProjectID"
    private var observers: [NSObjectProtocol] = []

    init(store: ProjectStore = .shared, defaults: UserDefaults = .standard) {
        self.store = store
        self.defaults = defaults
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.appDidEnterBackground() }
        })
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    /// How the app starts: on the projects list, nothing open. With `demo` (the launch argument `-demo`, for the
    /// screenshot tests): a sample project in a store of its own in a new temporary folder, opened at once, so
    /// nothing the user made is read or changed.
    @MainActor
    static func launch(demo: Bool) async -> AppSession {
        guard demo else {
            VerifiedShare.scheduleCleanup()
            ProjectStore.shared.reload()
            let session = AppSession()
            // In the background: it reads every project file, and the list shouldn't wait for that.
            Task { @MainActor in await session.checkForRecoveries() }
            // Exports left waiting when the app last ended go on (ExportQueueRunner.swift).
            ExportQueueRunner.shared.startIfNeeded()
            return session
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Demo-" + UUID().uuidString, isDirectory: true)
        let store = ProjectStore(root: root)
        // Not the user's own: their last project is neither read nor changed.
        let session = AppSession(store: store, defaults: UserDefaults(suiteName: "demo-session") ?? .standard)
        do {
            let project: Project
            #if DEBUG
            let dialogue = ProcessInfo.processInfo.arguments.contains("-demoGameDialogue")
            if dialogue { project = try await GameDialogueDemo.make(in: store) }
            else { project = try await SampleMedia.makeDemoProject(in: store) }
            #else
            project = try await SampleMedia.makeDemoProject(in: store)
            #endif
            store.reload()
            try session.openProject(project.id)
            #if DEBUG
            if dialogue, let model = session.current { await GameDialogueDemo.selectOpeningLine(in: model) }
            if ProcessInfo.processInfo.arguments.contains("-demoSaveConflict"), let model = session.current {
                model.renameProject("My edit")
                try store.rename(project.id, to: "Other edit")
            }
            // Synthetic words on the demo's nine-second tone require no speech or microphone access.
            if ProcessInfo.processInfo.arguments.contains("-demoSpeakers"), let model = session.current,
               let mediaID = project.audioTracks.first?.clips.first?.mediaID {
                let overlap = ProcessInfo.processInfo.arguments.contains("-demoSpeakerOverlap")
                let words = ["Can", "you", "hear", "me?", "Loud", "and", "clear."].enumerated().map { index, text in
                    TranscriptWord(text: text, start: Time(seconds: Double(index) * 0.5),
                                   duration: Time(seconds: overlap && index == 3 ? 0.75 : 0.4), speaker: index < 4 ? 0 : 1)
                }
                try model.transcripts.save(Transcript(mediaID: mediaID, locale: "en-US", words: words))
            }
            if ProcessInfo.processInfo.arguments.contains("-demoCaptionDrafts"), let model = session.current {
                await model.fillMediaDetails()
                await model.fillAudioStreams()
                await model.open()
                let windows = [TimeRange(start: Time(seconds: 1), end: Time(seconds: 3)),
                               TimeRange(start: Time(seconds: 5), end: Time(seconds: 7))]
                let lines = [TimedCaption(text: "Here we go.", range: windows[0]),
                             TimedCaption(text: "Check **** now.", range: windows[1])]
                if model.edit("Captions", { _ = try $0.addCaptions(timed: lines) }),
                   let track = model.project.captionTracks.first {
                    model.captionProgress.rememberGaps([], drafts: CaptionDraft.lines(in: track, windows: windows), in: model)
                }
            } else if ProcessInfo.processInfo.arguments.contains("-demoCaptionGaps"), let model = session.current {
                // Finish metadata discovery before pinning the sample timecodes.
                await model.fillMediaDetails()
                await model.fillAudioStreams()
                await model.open()
                let line = TimeRange(start: Time(seconds: 8), duration: Time(seconds: 1))
                if model.edit("Captions", { _ = try $0.addCaptions([(text: "Closing.", range: line)]) }) {
                    model.captionProgress.rememberGaps([
                        TimeRange(start: Time(seconds: 1), end: Time(seconds: 3)),
                        TimeRange(start: Time(seconds: 5), end: Time(seconds: 7))
                    ], in: model)
                }
            }
            #endif
        } catch {
            let model = EditorModel(project: Project(name: "Demo"), store: store)
            model.message = "Couldn't make the sample project: \(error.localizedDescription)"
            session.current = model
        }
        return session
    }

    /// The project open last time, if it is still on the device (for a "continue editing" place in the list).
    /// The app doesn't open it by itself.
    var lastProjectID: UUID? {
        guard let text = defaults.string(forKey: AppSession.lastProjectKey), let id = UUID(uuidString: text),
              store.contains(id) else { return nil }
        return id
    }

    // MARK: Opening and closing

    /// Opens a project in the editor, closing the one open before. The editor's screen calls `model.open()` to
    /// open its media, as before.
    @MainActor
    @discardableResult
    func openProject(_ id: UUID) throws -> EditorModel {
        try openProject(id, prepared: nil)
    }

    /// The library can stay interactive while saved speech is decoded. A
    /// cancelled tap must not publish a model or run transcript recovery.
    @MainActor
    func openFromLibrary(_ id: UUID, stillCurrent: @MainActor () -> Bool) async throws {
        try Task.checkCancellation()
        guard current == nil, stillCurrent() else { return }
        let token = UUID()
        pendingOpen = token
        defer { if pendingOpen == token { pendingOpen = nil } }
        let folder = store.folder(id).appendingPathComponent("Transcripts", isDirectory: true)
        let prepared = try await TranscriptStore.prepare(folder: folder)
        try Task.checkCancellation()
        guard stillCurrent(), pendingOpen == token, current == nil else { return }
        // Read the project after the await. A relink or deletion in another
        // scene must win, even if its transcript folder was already cached.
        _ = try openProject(id, prepared: prepared)
    }

    @MainActor
    private func openProject(_ id: UUID, prepared: TranscriptStore.Preparation?) throws -> EditorModel {
        if let current, current.project.id == id { return current }
        let project = try store.open(id)
        guard closeProject() else { throw SessionError.unsaved }
        let model = try EditorModel(opening: project, store: store, preparedTranscripts: prepared)
        store.opened(model)
        current = model
        defaults.set(id.uuidString, forKey: AppSession.lastProjectKey)
        return model
    }

    /// Makes a new project and opens it. A name of nothing but spaces becomes "Untitled".
    @MainActor
    @discardableResult
    func newProject(name: String, settings: ProjectSettings = ProjectSettings()) throws -> EditorModel {
        if let current, !current.readyToLeave || !current.saveNow() { throw SessionError.unsaved }
        let project = try store.create(name: name, settings: settings)
        return try openProject(project.id)
    }

    /// Back to the projects list: saves first, stops playing, makes the project's picture if it is due, and lets go
    /// of the player.
    @MainActor
    @discardableResult
    func closeProject() -> Bool {
        pendingOpen = nil
        guard let model = current else { return true }
        guard model.readyToLeave, model.saveNow() else { return false }
        finish(model)
        return true
    }

    enum SessionError: LocalizedError {
        case unsaved
        var errorDescription: String? { "Finish saving the current project before switching." }
    }

    @MainActor
    func finish(_ model: EditorModel) {
        model.retire()
        current = nil
        // The picture is taken at the playhead, so the player goes once it is made (at once when none is due).
        Task { @MainActor in
            if self.store.savedProject(model.rootProject.id) == model.rootProject {
                await self.store.thumbnailer.flush(model)
            }
            model.release()
        }
    }

    // MARK: The projects list

    /// A copy of a project with all its media, named "<name> copy". The open project is saved first, so the copy
    /// has its latest changes.
    @MainActor
    @discardableResult
    func duplicateProject(_ id: UUID) throws -> ProjectSummary {
        if let current, current.project.id == id, !current.ownsSavedSource() || !current.saveNow() { throw SessionError.unsaved }
        return try store.duplicate(id)
    }

    /// Renames a project; the open one through its model, so its next save doesn't put the old name back.
    @MainActor
    func renameProject(_ id: UUID, to name: String) throws {
        if let current, current.project.id == id {
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw ProjectStore.Failure.noName }
            current.renameProject(name)
            guard current.saveNow() else { throw SessionError.unsaved }
        } else {
            try store.rename(id, to: name)
        }
    }

    /// Removes a project and its media for good (the screen asks the user first). The open one is closed first.
    /// False if it couldn't be removed.
    @MainActor
    @discardableResult
    func deleteProject(_ id: UUID) -> Bool {
        guard !store.isEditing(id, excluding: current) else { return false }
        let owner = current?.project.id == id ? current : nil
        if let owner {
            guard owner.readyToLeave, owner.saveNow(), store.savedProject(id) == owner.rootProject else { return false }
        }
        guard let name = store.summary(id)?.name,
              let review = try? reviewDeletion(id, name: name, excluding: owner), !review.damaged else { return false }
        if let owner {
            owner.release()
            current = nil
        }
        do {
            try deleteProject(review)
            return true
        } catch { return false }
    }

    @MainActor
    func didDeleteProject(_ id: UUID) {
        recoveries.removeAll { $0.id == id }
        if defaults.string(forKey: AppSession.lastProjectKey) == id.uuidString {
            defaults.removeObject(forKey: AppSession.lastProjectKey)
        }
    }

    // MARK: The app in the background

    /// Saves the open project (the system may end the app from here without warning) and makes its picture if
    /// one is waiting.
    @MainActor
    func appDidEnterBackground() {
        guard let model = current else { return }
        if model.isRecordingVoiceOver { model.stopVoiceOver() }
        guard model.saveNow(), store.savedProject(model.rootProject.id) == model.rootProject else { return }
        // Best effort: the app has a few seconds before it is suspended, and the picture is made again later.
        Task { @MainActor in await self.store.thumbnailer.flush(model) }
    }
}

extension EditorModel {
    var readyToLeave: Bool {
        !isDragging && !isImporting && !exporter.isExporting && !isRecordingVoiceOver && pendingVoiceOvers == 0
    }
}
