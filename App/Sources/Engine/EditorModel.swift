import Combine
import Darwin
import EditorCore
import Foundation
import os
import SwiftUI

/// Why an import failed, for the device's log (Console app, or Xcode while debugging).
let importLog = Logger(subsystem: "com.destinovacall.editor", category: "import")

/// One open project: what the screens read and the only thing they call. Used from the main thread.
final class EditorModel: ObservableObject {
    let store: ProjectStore
    let library: MediaLibrary
    let player: PlayerEngine
    let speakerAudition = SpeakerAudition()
    weak var sourcePlayback: WorkspaceSourcePlayback?
    let exporter: Exporter
    let thumbnails: ThumbnailCache
    /// The shapes of the project's sounds, for the timeline. Made in the background and kept in the project's folder.
    let waveforms: WaveformCache
    /// Proxies, optimised copies and media housekeeping; see EditorModel+Media.swift. Observe it for proxy progress.
    let mediaManager: MediaManager
    /// Heavy stretches rendered ahead of time; see EditorModel+RenderCache.swift. Observe it for the render bar.
    private(set) var loadedRenderCache: RenderCacheController?
    var renderCache: RenderCacheController {
        get {
            if let loadedRenderCache { return loadedRenderCache }
            let cache = RenderCacheController(model: self)
            loadedRenderCache = cache
            return cache
        }
        set { loadedRenderCache = newValue }
    }

    @Published private(set) var history: History {
        didSet {
            if oldValue.project.media != history.project.media {
                transcripts.rememberAddedMedia(history.project.media)
            }
        }
    }
    /// The selected clip, if any: the one the inspector shows. With several selected (`selectedClipIDs`), the one
    /// chosen last. Setting it to a clip that isn't among `selectedClipIDs` selects that clip alone.
    @Published var selection: UUID? = nil {
        didSet { if selection != oldValue { selectionChanged() } }
    }
    /// Every clip chosen (tapped, Shift-tapped, Select All…), `selection` among them; the clips linked and grouped
    /// with them are selected too (`selectedIDs`). See EditorModel+Clipboard.swift.
    @Published var selectedClipIDs: Set<UUID> = []
    /// False until the project's media is open and the timeline can play.
    @Published private(set) var isOpen = false
    @Published private(set) var isImporting = false
    /// Something to tell the user (an import that failed…). The interface shows it and sets it back to nil.
    @Published var message: String? = nil
    /// A voice-over is being recorded (`startVoiceOver`).
    @Published private(set) var isRecordingVoiceOver = false
    /// How loud the microphone is while recording a voice-over, 0…1, about 20 times a second.
    @Published private(set) var voiceOverLevel: Float = 0
    // A stopped take still belongs to this project until its audio has loaded.
    @Published var pendingVoiceOvers = 0
    /// Records voice-overs; see EditorModel+VoiceOver.swift.
    let voiceOver = VoiceOverRecorder()
    let voiceOverRecovery: VoiceOverRecovery
    /// An unanswered microphone prompt must not start a take after closing the editor.
    var voiceOverRequest: UUID?
    /// How far making captions has got; see EditorModel+Captions.swift.
    let captionProgress = CaptionProgress()
    /// How far transcribing media files has got; see EditorModel+Transcripts.swift.
    let transcriptProgress = CaptionProgress()
    /// The media files' transcripts, kept beside the project; see EditorModel+Transcripts.swift.
    let transcripts: TranscriptStore
    /// How far an import from the photo gallery has got; see EditorModel+Gallery.swift.
    let galleryImport = GalleryImportProgress()
    /// How far pasting or dropping media from other apps has got; see EditorModel+Paste.swift.
    let pasteProgress = GalleryImportProgress()
    /// The colour scopes of the frame on screen, while a scope panel is open (`showScopes`); see EditorModel+Color.swift.
    @Unannounced var scopes: ScopeImages? = nil
    let scopeMonitor = ScopeMonitor()

    /// How far making reversed copies of files for reversed clips has got; see EditorModel+Speed.swift.
    let reverseProgress = ReverseProgress()
    var mouthMasks = MouthMaskCache()
    /// How far a clip analysis (stabilisation, tracking, faces, reframing) has got; see EditorModel+Tracking.swift.
    let analysis = AnalysisProgress()
    /// The mix's levels while it plays, and how far a loudness measurement has got; see EditorModel+Audio.swift.
    let audioMeters = AudioMeters()
    let loudnessProgress = LoudnessProgress()
    /// Beat detection, sync by sound and silence finding going on; see EditorModel+AudioAnalysis.swift.
    let audioAnalysis = AudioAnalysisProgress()
    /// Reading a recording for highlights; see EditorModel+Highlights.swift.
    let highlightProgress = HighlightProgress()
    /// The media's sound read for analysis, kept while the project is open.
    lazy var analysisAudio = AnalysisAudioCache(library: library)
    /// Dragged clips and edges also snap to the music's beats (`snapPoints(ignoring:extra:)`).
    @Published var snapToBeats = false
    /// The project's saved versions (automatic, before risky operations, and named); see EditorModel+Versions.swift.
    let versionKeeper: VersionKeeper
    /// How smoothly the preview plays, and what the automatic quality does about it (`performanceState`); see
    /// PerformanceMonitor.swift. Observe it alone for a performance indicator or playback overlay.
    let performance = PerformanceMonitor()

    /// The nested sequences opened for editing, outermost first; empty on the main timeline. Changed only by
    /// `openSequence` / `closeSequence` (EditorModel+Nesting.swift).
    @Published var timelinePath: [UUID] = []
    /// Where the playhead was on each timeline `timelinePath` left, to go back there on close.
    var timelineTimes: [Time] = []

    /// The timeline being edited: the whole project, or, inside a nested sequence (`timelinePath`), a view of it
    /// whose `tracks` are that sequence's (`Project.focused(on:)`). Every edit goes through it (`edit`).
    var project: Project {
        guard let open = timelinePath.last, let view = history.project.focused(on: open) else { return history.project }
        return view
    }
    /// The whole project, as it is saved and exported.
    var rootProject: Project { history.project }
    var selectedClip: Clip? { selection.flatMap { project.clip($0) } }
    var canUndo: Bool { history.canUndo }
    var canRedo: Bool { history.canRedo }
    var undoName: String? { history.undoName }
    var redoName: String? { history.redoName }

    /// Why an export didn't start.
    enum Failure: LocalizedError {
        case nothingToExport, alreadyExporting

        var errorDescription: String? {
            switch self {
            case .nothingToExport: return "There is nothing on the timeline to export."
            case .alreadyExporting: return "An export is already going on."
            }
        }
    }

    /// The black video the timeline builder puts under everything; made in `open()`.
    private(set) var filler: MediaLibrary.Loaded?
    /// True once the media is open: from then on the player follows the project. `isOpen` says so to the screens
    /// right after, when the player has its first timeline.
    private var mediaIsOpen = false
    /// The opening that is going on or done: a second `open()` waits for it instead of starting over.
    private var opening: Task<Void, Never>?
    /// The project as it was when the drag that is going on began; nil outside a drag.
    private var dragStart: Project?
    /// The project the player's timeline was last built from: after a change, the player only gets a new one if
    /// the project differs from it.
    private var shown: Project?
    private var shownSources: UInt64 = 0
    /// The project as the store has it, which is how it is on disk: only a project that differs from it is
    /// written. Asked of the store each time, so a file that something else wrote meanwhile is noticed.
    private var saved: Project? { store.savedProject(project.id) }
    /// Compare against what this window last saved as well as what is now on disk.
    /// A background notification must never write an untouched stale window back.
    private var saveBase: Project?
    private(set) var retired = false
    enum SaveConflict: Equatable { case changed, removed }
    @Published var saveConflict: SaveConflict?
    let conflictOwner = ConflictDrafts.Owner()
    @Published private(set) var conflictBackupFailed = false
    /// Deleted while this model was still at work (an import can go on long after its screen is gone): nothing
    /// may bring the project back.
    var isGone: Bool { retired || (saveBase != nil && saved == nil) }
    private var pendingSave: DispatchWorkItem?
    private var exporting = false
    var pendingImports: [MediaImportReceipt] = []
    /// How many imports are going on (the photo picker, the Files app and the gallery can overlap).
    var imports = 0 {
        didSet { if isImporting != (imports > 0) { isImporting = imports > 0 } }
    }
    /// The next showing of a drag's state in the player, and when the last one was (`scheduleLivePreview`).
    private var livePreview: DispatchWorkItem?
    private var lastLivePreview: TimeInterval = 0
    /// Media whose import finished during a drag: it goes on the timeline when the drag is over, where it was
    /// meant to go (nil: the playhead and the first free track).
    private var waitingMedia: [(items: [MediaItem], time: Time?, track: UUID?, path: [UUID],
                                revisions: [String: MediaFileIdentity])] = []
    typealias ScannedDetail = (id: UUID, fileName: String, result: MediaDetailsReader.Result)
    let scannedPanel = PassthroughSubject<(before: Project, after: Project), Never>()
    private var waitingMetadata: [(inout Project) -> Void] = []
    /// The change being shown came from background work (file details read, a proxy or reversed copy ready, render
    /// cache files), not from the user: while playing, the player keeps its timeline (`rebuildWaits`).
    private var backgroundChange = false
    /// The player's timeline is to be built again once playing stops: replacing it while playing restarts the
    /// picture, which is seen as the preview jumping or refreshing.
    private var rebuildWaits = false
    /// Drag previews are built here, off the main thread (`showLive`).
    private let buildQueue = DispatchQueue(label: "editor.timeline-build", qos: .userInteractive)
    private var liveBuild = LivePreviewBuild()
    private var watching: Set<AnyCancellable> = []

    /// A drag is going on (between `beginDrag` and its end).
    var isDragging: Bool { dragStart != nil }

    /// Every beginDrag invalidates the previous preview generation. An old control's
    /// release or cancellation must never finish a later drag, even on the same clip.
    var activeDragToken: Int? { isDragging ? liveBuild.generation : nil }

    /// A model the export queue makes to render a snapshot of a project (ExportQueueRunner.swift): it never saves,
    /// never builds a preview, and leaves the project's proxies and media files alone (the editor's model does that).
    let exportOnly: Bool

    // A demo or test must never read, start or clear the user's real exports.
    @MainActor private(set) lazy var exportQueue: ExportQueueRunner = {
        if store === ProjectStore.shared { return .shared }
        let folder = store.root.appendingPathComponent("DemoExports", isDirectory: true)
        return ExportQueueRunner(store: store, folder: folder,
                                 outputFolder: folder.appendingPathComponent("Files", isDirectory: true))
    }()

    /// The picker can hold a project while another window replaces a recording.
    /// Check before creating TranscriptStore: opening a stale source could switch
    /// the other editor's words back before the first autosave even runs.
    convenience init(opening project: Project, store: ProjectStore,
                     preparedTranscripts: TranscriptStore.Preparation? = nil) throws {
        guard store.savedProject(project.id) == project else { throw ProjectStore.Failure.changed }
        self.init(project: project, store: store, preparedTranscripts: preparedTranscripts)
        saveBase = project
    }

    init(project: Project, store: ProjectStore = .shared, exportOnly: Bool = false,
         preparedTranscripts: TranscriptStore.Preparation? = nil) {
        self.store = store
        self.exportOnly = exportOnly
        let library = MediaLibrary(folder: store.mediaFolder(project.id))
        self.library = library
        voiceOverRecovery = VoiceOverRecovery(project: project.id, media: library.folder)
        player = PlayerEngine()
        exporter = Exporter()
        thumbnails = ThumbnailCache(library: library)
        let waveformFolder = store.folder(project.id).appendingPathComponent("Waveforms", isDirectory: true)
        waveforms = WaveformCache(library: library, folder: waveformFolder)
        mediaManager = MediaManager(library: library, projectFolder: store.folder(project.id))
        transcripts = TranscriptStore(folder: store.folder(project.id).appendingPathComponent("Transcripts", isDirectory: true),
                                      media: exportOnly ? [] : project.media, prepared: preparedTranscripts)
        history = History(project)
        versionKeeper = VersionKeeper(projectFolder: store.folder(project.id))
        // So the compositor finds the project's stabilisation analyses.
        StabilizationLibrary.shared.register(folder: store.folder(project.id)
            .appendingPathComponent(StabilizationLibrary.folderName, isDirectory: true))
        // A project the store doesn't have yet is written by the first save.
        saveBase = store.savedProject(project.id)
        voiceOver.onChange = { [weak self] recording, level in
            guard let self else { return }
            if self.isRecordingVoiceOver != recording { self.isRecordingVoiceOver = recording }
            // Set on every reading, even an unchanged one: screens read `voiceOverElapsed` when this changes.
            self.voiceOverLevel = level
        }
        voiceOver.onStoppedByItself = { [weak self] in
            guard let file = self?.voiceOver.url else { return }
            Task { @MainActor in
                guard let self, self.voiceOver.url == file, self.voiceOver.isRecording else { return }
                self.stopVoiceOver()
                self.message = "Recording was interrupted. Check the end of your take before continuing."
            }
        }
        if !exportOnly { mediaManager.attach(to: self) }
        // The export queue picks up what was left waiting when the app last ended (the user's own projects only).
        if !exportOnly, store === ProjectStore.shared {
            Task { @MainActor in ExportQueueRunner.shared.startIfNeeded() }
        }
        performance.attach(to: player)
        performance.onMemoryWarning = { [weak self] in
            guard let self else { return }
            self.thumbnails.trim()
            self.waveforms.trim()
            self.analysisAudio.removeAll()
            // A warning must never create a cache, scan its files or start
            // a render timer in a queue-only editor.
            self.loadedRenderCache?.trimMemory()
        }
        player.$isPlaying.removeDuplicates().sink { [weak self] playing in
            // Sent before the value changes: looked at once it has.
            guard !playing else { return }
            DispatchQueue.main.async { self?.playingStopped() }
        }.store(in: &watching)
    }

    /// `projectChanged` for the user's own edit, even one made while background work's change is being shown
    /// (media placed when a drag ends): the player follows at once, also while playing.
    private func userChanged() {
        let was = backgroundChange
        backgroundChange = false
        defer { backgroundChange = was }
        projectChanged()
    }

    /// Builds the player's timeline now if background work asked for it while playing.
    private func playingStopped() {
        guard rebuildWaits, !player.isPlaying, dragStart == nil else { return }
        rebuildWaits = false
        projectChanged()
    }

    /// Opens the project's media and gives the player its timeline. Safe to call twice: a later call waits for the
    /// first one.
    @MainActor
    func open() async {
        let task: Task<Void, Never>
        if let opening {
            task = opening
        } else {
            // A task of its own: the caller's can be cancelled half-way (its screen went away), which would leave
            // files half-opened for good, and the same model can be shown again later.
            task = Task { @MainActor in await self.openMedia() }
            opening = task
        }
        await task.value
    }

    /// Pauses and saves now.
    func close() {
        sourcePlayback?.stop()
        speakerAudition.stop()
        if audioAnalysis.job == .remix { audioAnalysis.cancel() }
        cancelHighlights()
        cancelCaptions()
        cancelAnalysis()
        // A drag that never ended (its screen went away under the finger) didn't happen.
        cancelDrag()
        // A voice-over going on is kept, as if stopped.
        voiceOverRequest = nil
        if voiceOver.isRecording, let file = voiceOver.url {
            Task { @MainActor in
                guard self.voiceOver.url == file else { return }
                self.stopVoiceOver()
            }
        }
        player.pause()
        saveNow()
    }

    // MARK: Edits

    /// Make an empty sequence from Main and edit it immediately. Opening it runs
    /// projectChanged once, so we never rebuild Main just to unload it again.
    @discardableResult
    func newSequence(name: String = "") -> UUID? {
        guard timelinePath.isEmpty, !isDragging else { return nil }
        var next = history
        guard let id = try? next.perform("New sequence", { try $0.newSequence(name: name) }) else {
            message = "Couldn’t create a sequence."
            return nil
        }
        history = next
        openSequence(id)
        return id
    }

    /// One edit as one undo step. False (and nothing changes) if the edit isn't possible.
    @discardableResult
    func edit(_ name: String, _ change: (inout Project) throws -> Void) -> Bool {
        var next = history
        let open = timelinePath.last
        do {
            try next.perform(name) { root in
                guard let open else { return try change(&root) }
                // Inside a nested sequence: the edit works on its tracks, then goes back into the project.
                guard var view = root.focused(on: open) else { throw NestError.noSuchSequence }
                try change(&view)
                root.absorb(view)
            }
        } catch {
            // Ripple delete and speed changes also use the plain edit path.
            if !isDragging, error as? EditError == .syncLockedClipInTheWay {
                message = EditorModel.describe(error)
            }
            return false
        }
        // An edit that leaves everything as it was is no undo step, and nobody needs to hear of it.
        guard next.project != history.project else { return true }
        history = next
        userChanged()
        return true
    }

    /// `edit` on the whole project, even inside a nested sequence: for changes that need every timeline (media
    /// housekeeping, the Project panel). One undo step; false (and nothing changes) if it isn't possible.
    @discardableResult
    func editProject(_ name: String, _ change: (inout Project) throws -> Void) -> Bool {
        var next = history
        do { try next.perform(name, change) } catch { return false }
        guard next.project != history.project else { return true }
        history = next
        userChanged()
        return true
    }

    /// The same as `editProject` (the main timeline as `tracks` even while a nested sequence is open), under the
    /// name the scene tools use.
    @discardableResult
    func editRoot(_ name: String, _ change: (inout Project) throws -> Void) -> Bool { editProject(name, change) }

    /// Changes the project in every undo and redo state, with no undo step of its own: for facts read from media
    /// files (`Project.setDetails`). When it leaves the media items as they were, the player keeps its timeline.
    func amendWithoutUndo(afterDrag: Bool = false, _ change: @escaping (inout Project) -> Void) {
        // The timeline revalidates the original project snapshot at release.
        // A background scan must not invalidate an otherwise valid move.
        if afterDrag, isDragging {
            waitingMetadata.append(change)
            return
        }
        let before = rootProject
        let wasShown = shown == project
        history.amendEverywhere(change)
        if let start = dragStart {
            var amended = start
            change(&amended)
            dragStart = amended
        }
        guard rootProject != before else { return }
        if wasShown, rootProject.media == before.media { shown = project }
        backgroundChange = true
        defer { backgroundChange = false }
        projectChanged()
    }

    /// From here to `endDrag` or `cancelDrag`, edits change the project (the timeline follows the finger) but the
    /// player keeps its timeline and nothing is saved.
    func beginDrag() {
        guard dragStart == nil else { return }
        liveBuild.invalidate()
        dragStart = project
        history.beginDrag()
        // What was waiting to be saved is saved after the drag.
        cancelSave()
    }

    /// Everything since `beginDrag` becomes one undo step.
    func endDrag(_ name: String) {
        guard dragStart != nil else { return }
        dragStart = nil
        history.endDrag(name)
        projectChanged()
    }

    /// Puts everything back as it was at `beginDrag`.
    func cancelDrag() {
        guard dragStart != nil else { return }
        dragStart = nil
        history.cancelDrag()
        projectChanged()
    }

    func undo() {
        guard history.canUndo || dragStart != nil else { return }
        var next = history
        next.undo()
        restoreHistory(next)
    }

    func redo() {
        guard history.canRedo || dragStart != nil else { return }
        var next = history
        next.redo()
        restoreHistory(next)
    }

    private func restoreHistory(_ next: History) {
        // Titles and adjustment layers have no recording. A conflict should
        // not prevent undo of a local edit that cannot switch transcript files.
        if history.project.media != next.project.media,
           history.project.media.filter(\.hasFile) != next.project.media.filter(\.hasFile) {
            guard ownsSavedSource() else { return }
            do {
                try transcripts.followRelinkHistory(from: history.project, to: next.project)
            } catch {
                message = "Couldn’t switch the saved transcript. The recording hasn’t changed."
                return
            }
        }
        voiceOverRecovery.undo(from: history.project, to: next.project)
        dragStart = nil
        history = next
        projectChanged()
    }

    // MARK: Ready-made edits, one undo step each

    /// From the Files app: security-scoped access handled here.
    @MainActor
    func importFiles(_ urls: [URL]) async {
        guard !urls.isEmpty, !isGone, !Task.isCancelled else { return }
        let progress = galleryImport
        guard !progress.isRunning else {
            message = "Wait for the current import to finish or cancel it first."
            return
        }
        let path = timelinePath, time = player.time
        imports += 1
        progress.begin(urls.count, files: true)
        defer {
            progress.end()
            imports -= 1
        }
        let job = Task { @MainActor in await self.runImport(files: urls, at: time, path: path) }
        progress.attach(job)
        await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
    }

    /// A media item of the project, onto the timeline at the playhead. A video's sound goes on an audio track as a
    /// clip linked to the picture.
    /// `streams`: for a file with several sound tracks, one clip per track or one of them all (nil: the
    /// project's `audioStreamLayout`; AudioStreams.swift).
    func place(_ mediaID: UUID, streams: AudioStreamLayout? = nil) {
        guard let item = project.mediaItem(mediaID) else { return }
        guard let track = EditorModel.track(for: item.kind, in: project) else {
            message = EditorModel.lockedMessage(item.kind)
            return
        }
        let time = player.time
        edit("Add clip") {
            $0.matchFirstVideo(item)
            _ = try $0.insert(media: mediaID, inTrack: track, at: time, streams: streams)
        }
    }

    /// The selected clip if the playhead is in it, else every clip under it.
    func splitAtPlayhead() {
        let cut = project.settings.frameRate.snap(player.time)
        if let clip = selectedClip, cut > clip.start, cut < clip.end {
            edit("Split") { _ = try $0.split(clip.id, at: cut) }
        } else {
            edit("Split") { $0.splitAll(at: cut) }
        }
    }

    /// Deletes the selected clips, with the clips linked and grouped with them. With `ripple`, the gaps close.
    func deleteSelection(ripple: Bool = false) {
        let ids = selectedIDs
        guard let id = selection ?? ids.first else { return }
        let name = ripple ? "Ripple delete" : "Delete"
        // One clip (and its links) alone: as it always was.
        if ids.count <= 1 || Set(ids) == Set(project.linkedClips(of: id).map(\.id)) {
            edit(name) { try $0.remove(id, ripple: ripple) }
        } else {
            edit(name) { try $0.remove(clips: ids, ripple: ripple) }
        }
    }

    func addTrack(_ kind: TrackKind) {
        edit(kind == .video ? "Add video track" : "Add audio track") { _ = $0.addTrack(kind) }
    }

    /// The selected clip.
    func setSpeed(_ speed: Double) {
        guard let id = selection, speed.isFinite else { return }
        edit("Change speed") { _ = try $0.setSpeed(id, speed) }
    }

    /// Volume, opacity, transform… of the selected clip.
    func adjustSelection(_ name: String, _ change: (inout Clip) -> Void) {
        guard let id = selection else { return }
        edit(name) { project in
            try project.adjust(id, change)
            // A value that is no number (a gesture that divided by a width of zero…) can't be drawn and can't be
            // written to the project file: the change is refused.
            guard let clip = project.clip(id), EditorModel.isDrawable(clip) else { throw EditError.outOfRange }
        }
    }

    /// Renders the timeline to a temporary .mp4 named after the project and gives its place.
    @MainActor
    func export(quality: Exporter.Quality = .h264) async throws -> URL {
        guard !exporting else { throw Failure.alreadyExporting }
        exporting = true
        defer { exporting = false }
        // The media must be open, or the file would come out black and silent.
        await openForExport()
        await waitForReversedMedia()
        let sources = try validateExportSources(rootProject, range: TimeRange(start: .zero, duration: rootProject.duration),
                                                video: true, audio: true)
        // The whole project, also while a nested sequence is open.
        // HDR as the project only where the codec carries it (HEVC); H.264 is SDR, tone mapped.
        let color = rootProject.colorPipeline(output: quality == .hevc ? nil : .sdr)
        guard let built = CompositionBuilder.build(rootProject.withoutGradePreviews(), library: library,
                                                   filler: filler, color: color, exportAudio: sources) else {
            throw Failure.nothingToExport
        }
        // The preview doesn't keep playing (and decoding the same files) under the export.
        player.pause()
        let output = try TemporaryExport()
        let url = output.folder.appendingPathComponent(EditorModel.fileName(for: project.name) + ".mp4")
        try await exporter.export(built, to: url, quality: quality, temporary: output)
        return url
    }

    // MARK: Opening and importing

    @MainActor
    private func openMedia() async {
        await library.open(project.media)
        guard !retired else { return }
        if !exportOnly { mediaManager.projectOpened(project.media) }
        filler = await SampleMedia.filler()
        guard !retired else { return }
        mediaIsOpen = true
        if exportOnly {
            // Only what an export needs: reversed copies; no preview, no saving, no media details.
            prepareReversedMedia()
            isOpen = true
            return
        }
        projectChanged()
        prepareReversedMedia()
        warnAboutMutedCensors()
        if !exportOnly, message == nil, ReverseSpeech.first(in: rootProject) != nil {
            message = ReverseSpeech.notice
        }
        isOpen = true
        // Dates and codecs for the Project panel, for media from before they were kept (EditorModel+Bins.swift),
        // and the sound tracks of files from before those were noted (EditorModel+AudioStreams.swift).
        Task { @MainActor in
            await self.fillMediaDetails()
            await self.fillAudioStreams(for: self.rootProject.media, afterDrag: true)
        }
    }

    // Only on opening the editor. Preview rebuilds must not interrupt editing.
    private func warnAboutMutedCensors() {
        guard message == nil else { return }
        let protected = rootProject.censoredMediaIDs
        guard !protected.isEmpty else { return }
        let muted = rootProject.media.filter { item in
            protected.contains(item.id) && library.entry(item.id)?.matchesCensorTracks(of: item) == false
        }
        guard let first = muted.first else { return }
        let source = muted.count == 1 ? "“\(first.name)”" : "\(muted.count) recordings"
        message = "Audio muted for \(source) because the tracks changed. Restore the original media and reopen the project to keep censored words hidden."
    }

    @MainActor
    private func runImport(files urls: [URL], at time: Time, path: [UUID]) async {
        let progress = galleryImport
        let generation = progress.generation
        var batch: MediaImportBatch
        do { batch = try MediaImportBatch(root: store.root) }
        catch { message = "Couldn’t prepare the import. Check available storage."; return }
        defer { batch.cleanUp() }
        var problem: String?
        let originals = await MediaImportStorage.selections(urls)
        guard !Task.isCancelled, originals.count == urls.count else { return }
        for (index, url) in urls.enumerated() {
            if isGone || Task.isCancelled { break }
            progress.item(index)
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                try await batch.add(url, index: index, expected: originals[index]) { part in
                    Task { @MainActor in progress.within(index, part, generation: generation) }
                }
            } catch {
                if Task.isCancelled { break }
                importLog.error("Files import failed: \(String(describing: error), privacy: .private)")
                if EditorModel.isOutOfSpace(error) {
                    problem = "Storage is full. Free up space before importing more media."
                    break
                }
                if problem == nil { problem = "Couldn't open \(url.lastPathComponent): \(error.localizedDescription)" }
            }
        }
        let staged = await prepareImports(batch, progress: progress) { index, error in
            if EditorModel.isOutOfSpace(error) {
                problem = "Storage is full. Free up space before importing more media."
            } else if problem == nil {
                problem = "Couldn't open \(urls[index].lastPathComponent): \(error.localizedDescription)"
            }
        }
        progress.finishCopying()
        if Task.isCancelled || isGone {
            discard(staged)
            return
        }
        if let problem {
            message = urls.count == 1 ? problem : "Added \(staged.count) of \(urls.count) items. " + problem
        }
        await commitImports(staged, at: time, path: path)
    }

    /// An earlier item can disappear or be replaced while a later one is
    /// downloading. Check the batch before publishing any tracks or clip IDs.
    @MainActor
    @discardableResult
    func commitImports(_ staged: [MediaLibrary.Staged], at time: Time? = nil, track: UUID? = nil,
                       path: [UUID]? = nil) async -> [UUID] {
        guard !staged.isEmpty else { return [] }
        let destination = path ?? timelinePath
        let expected = staged.map { (library.url($0.item), $0.revision) }
        let intact = await Task.detached(priority: .userInitiated) {
            expected.map { MediaFileIdentity.readOnWorker($0.0) == $0.1 }
        }.value
        guard !Task.isCancelled, !isGone else {
            discard(staged)
            return []
        }
        var items: [MediaItem] = []
        var revisions: [String: MediaFileIdentity] = [:]
        for (media, verified) in zip(staged, intact) {
            guard verified else {
                library.discard(media)
                continue
            }
            if let playback = media.playback { library.install(playback, for: media.item.id) }
            items.append(media.item)
            revisions[media.item.fileName] = media.revision
        }
        if items.count < staged.count {
            message = "Added \(items.count) of \(staged.count) items. Some files changed or disappeared during import."
        }
        guard !items.isEmpty else { return [] }
        if dragStart == nil {
            addToTimeline(items, at: time, track: track, path: destination)
            // Dates and codec labels can arrive while editing. If the first
            // probe missed picture information, finish that check before export.
            if items.contains(where: { item in
                item.kind == .video && (item.color == nil || item.frameRate == nil || item.width == 0 || item.height == 0)
            }) {
                await fillMediaDetails(for: items, revisions: revisions)
            } else {
                scheduleImportDetails(items, revisions: revisions)
            }
        } else {
            // A drag takes every change into its own undo step, and can still be cancelled: this waits for its end.
            waitingMedia.append((items, time, track, destination, revisions))
        }
        return items.map(\.id)
    }

    private func scheduleImportDetails(_ items: [MediaItem], revisions: [String: MediaFileIdentity]) {
        Task(priority: .utility) { @MainActor [weak self] in
            await self?.fillMediaDetails(for: items, revisions: revisions)
        }
    }

    /// Removes what an import copied in for a project that was deleted meanwhile.
    func discard(_ staged: [MediaLibrary.Staged]) {
        let files = FileManager.default
        for media in staged { library.discard(media) }
        guard isGone else { return }
        // Copying made the project's folders anew. They go only if nothing else is in them.
        let folder = store.folder(project.id), media = store.mediaFolder(project.id)
        if (try? files.contentsOfDirectory(atPath: folder.path)) == [media.lastPathComponent],
           (try? files.contentsOfDirectory(atPath: media.path))?.isEmpty == true {
            // Another process can restore files after enumeration. Never
            // recursively remove a directory while cleaning up a cancelled batch.
            if rmdir(media.path) == 0 { _ = rmdir(folder.path) }
        }
    }

    /// Puts media in the project and on the timeline, as one undo step.
    private func addToTimeline(_ items: [MediaItem], at time: Time?, track wanted: UUID?, path: [UUID]) {
        // A long download can outlive the destination sequence. Preserve the
        // imported files without inserting clips in a different timeline.
        guard path == timelinePath, path.last.map({ rootProject.nestedSequence($0) != nil }) ?? true else {
            editProject("Add media") { $0.media.append(contentsOf: items) }
            message = "The sequence changed. Added \(items.count) to the Project bin only."
            saveNow()
            return
        }
        let playhead = time.map { max(.zero, project.settings.frameRate.snap($0)) } ?? player.time
        var locked: MediaKind?
        edit("Add media") { project in
            project.media.append(contentsOf: items)
            // An empty project takes the first video's frame rate (and size, if nobody picked one), before
            // anything is placed with the old ones.
            if let first = items.first(where: { $0.kind == .video }), EditorModel.track(for: .video, in: project) != nil {
                project.matchFirstVideo(first)
            }
            // On a fresh timeline Core can append in picker order. Its track tails
            // already include any linked sound, including additional streams.
            let append = project.isEmpty && playhead == .zero
            // Per track, where the clip that was placed last ends.
            var ends: [UUID: Time] = [:]
            for item in items {
                guard let trackID = EditorModel.track(for: item.kind, in: project, preferring: wanted) else {
                    locked = item.kind
                    continue
                }
                if append {
                    _ = try? project.append(media: item.id, toTrack: trackID)
                    continue
                }
                // The first one as near to the playhead as there is room; each next one after the one before
                // it, in the order they were chosen, skipping what is in the way.
                var start = playhead
                if let end = ends[trackID], let track = project.track(trackID) {
                    let length = EditorModel.length(of: item, in: project)
                    start = EditorModel.freeStart(on: track, from: end, length: length)
                }
                // A video's sound goes on an audio track as a clip linked to the picture (`Project.insert`).
                if let clip = try? project.insert(media: item.id, inTrack: trackID, at: start) {
                    for placed in project.linkedClips(of: clip.id) {
                        if let t = project.locate(placed.id)?.track { ends[project.tracks[t].id] = placed.end }
                    }
                }
            }
        }
        // The files are in the project all the same; they just couldn't go on the timeline.
        if let locked { message = EditorModel.lockedMessage(locked) }
        // The picker can finish after the scene's background save. Commit the
        // accepted batch before reading optional details or reporting completion.
        saveNow()
    }

    // MARK: After a change

    /// Brings the selection, the player and the saved file in line with the project. Called after every change.
    /// During a drag only the player's picture and sound follow (`scheduleLivePreview`); its end calls this again.
    func projectChanged() {
        guard dragStart == nil else {
            scheduleLivePreview()
            return
        }
        livePreview?.cancel()
        livePreview = nil
        if !waitingMedia.isEmpty {
            // The drag these waited for is over. Each one placed comes back here, with nothing left waiting.
            let waiting = waitingMedia
            waitingMedia = []
            for entry in waiting {
                addToTimeline(entry.items, at: entry.time, track: entry.track, path: entry.path)
                scheduleImportDetails(entry.items, revisions: entry.revisions)
            }
        }
        if !waitingMetadata.isEmpty {
            let pending = waitingMetadata
            waitingMetadata = []
            if !isGone {
                amendWithoutUndo { project in
                    for update in pending { update(&project) }
                }
            }
        }
        // An undo can take away a nested sequence that is open: back out to the timeline that still has it.
        var returnTime: Time?
        if let gone = timelinePath.firstIndex(where: { rootProject.nestedSequence($0) == nil }) {
            if timelineTimes.indices.contains(gone) { returnTime = timelineTimes[gone] }
            timelinePath.removeSubrange(gone...)
            timelineTimes.removeSubrange(min(gone, timelineTimes.count)...)
        }
        reconcileSelection()
        if mediaIsOpen, !exportOnly {
            let current = project
            if let shown, LivePreviewBuild.samePlaybackInputs(shown, current),
               shown == current || (shownSources == library.sourceGeneration && player.hasUsableTimeline) {
                // Keep the decoder, audio mix and pending seek while marking a take.
                self.shown = current
            } else if backgroundChange && player.isPlaying {
                rebuildWaits = true
            } else {
                rebuildWaits = false
                // A cleared snapshot, a different frame grid or a source swap needs a fresh item.
                // For other edits the built media segments decide whether reuse is possible.
                let reuse = shown?.settings.frameRate == current.settings.frameRate && shownSources == library.sourceGeneration
                shown = current
                player.load(buildForPlayer(), allowingReuse: reuse)
                prepareReversedMedia()
            }
        }
        // Seek after loading the parent. An empty sequence clamps every seek to zero.
        if let returnTime { player.seek(to: returnTime) }
        if exportOnly { return }
        if !retired && saveBase != rootProject {
            scheduleSave()
        } else {
            cancelSave()
            // Undo back to the loaded baseline resolves this editor's draft.
            if !retired { clearConflictDraft() }
        }
    }

    /// Gives the player its timeline again from the same project: media it plays became ready (a reversed copy).
    /// While playing, it waits until playing stops.
    func rebuildPlayer() {
        // Reverse preparation runs for queued exports too, and may finish
        // after an editor was released. Only a live editor has a preview.
        guard mediaIsOpen, !exportOnly, !retired else { return }
        guard dragStart == nil else {
            shown = nil   // built when the drag ends
            return
        }
        guard !player.isPlaying else {
            shown = nil
            rebuildWaits = true
            return
        }
        rebuildWaits = false
        shown = project
        player.load(buildForPlayer())
    }

    /// Gives the player its timeline again, built anew: the files the preview reads changed (a proxy is ready,
    /// proxies were turned on or off, an optimised copy took a file's place). Optional upgrades can wait
    /// for a pause. A changed or missing source needs correcting even while playing.
    func reloadPreview(immediately: Bool = false) {
        shown = nil
        backgroundChange = !immediately
        defer { backgroundChange = false }
        projectChanged()
    }

    /// The player's timeline of the project as it is now, built on the main thread, timed for the performance
    /// numbers. Makes any drag preview still being built elsewhere out of date.
    private func buildForPlayer() -> BuiltTimeline? {
        liveBuild.invalidate()
        shownSources = library.sourceGeneration
        let began = ProcessInfo.processInfo.systemUptime
        let built = CompositionBuilder.build(project, library: library, filler: filler, media: previewMedia,
                                             meters: audioMeters.bus)
        performance.built(seconds: ProcessInfo.processInfo.systemUptime - began)
        return built
    }

    /// Keep the render plan's immutable snapshot (including photo revisions)
    /// during drags. Only the placement callback belongs to the main thread.
    private static func detached(_ media: MediaResolver) -> MediaResolver {
        guard var units = media.rendered else { return media }
        units.placed = nil
        return media.rendering(units)
    }

    /// Shows a drag's newest state in the player, at most about 30 times a second: a slider or a gesture on a
    /// clip's scale, position, colour, volume… is seen while the finger moves. Only changes that leave every clip
    /// where it is in time: those swap the player's drawing and mix (`PlayerEngine.update`), which costs no file
    /// reads and doesn't interrupt playing. A drag that moves or trims clips is shown when it ends, as before:
    /// replacing the player's timeline many times a second would flash and stall the picture and make the
    /// timeline under the finger stutter.
    private func scheduleLivePreview() {
        guard mediaIsOpen, livePreview == nil else { return }
        let wait = max(0, lastLivePreview + 1.0 / 30 - ProcessInfo.processInfo.systemUptime)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.livePreview = nil
            self.showLive()
        }
        livePreview = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    ///
    /// The timeline is built on `buildQueue`, off the main thread, so a large timeline doesn't hold up the finger
    /// and the timeline under it; one build at a time, and when it is done the newest state is built next. Its
    /// result is used only during the same drag and if no main-thread rebuild superseded it.
    private func showLive() {
        guard !liveBuild.busy, dragStart != nil, mediaIsOpen, let shown else { return }
        let target = project
        guard !LivePreviewBuild.samePlaybackInputs(shown, target), LivePreviewBuild.sameTiming(target, shown),
              let generation = liveBuild.begin() else { return }
        lastLivePreview = ProcessInfo.processInfo.systemUptime
        let library = self.library, filler = self.filler, meters = audioMeters.bus
        let media = EditorModel.detached(previewMedia)
        buildQueue.async { [weak self] in
            let built = CompositionBuilder.build(target, library: library, filler: filler, media: media, meters: meters)
            DispatchQueue.main.async {
                guard let self else { return }
                let next = self.liveBuild.finish(generation, dragging: self.dragStart != nil, shown: self.shown,
                                                 target: target, current: self.project)
                if next.apply, let built, self.player.update(built) { self.shown = target }
                if next.follow { self.scheduleLivePreview() }
            }
        }
    }

    /// Saves a second from now, unless another change comes first and puts it off again.
    private func scheduleSave() {
        pendingSave?.cancel()
        // The work keeps hold of the model on purpose: a change made just before the screen goes away is still
        // saved.
        let work = DispatchWorkItem { self.saveNow() }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func cancelSave() {
        pendingSave?.cancel()
        pendingSave = nil
    }

    /// Version, transcript and analysis files are shared with the other windows.
    /// Even a locally untouched timeline must check before writing those files.
    func ownsSavedSource() -> Bool {
        guard !retired, !exportOnly else { return false }
        let disk = saved
        guard disk == saveBase else {
            if !isDragging, rootProject != saveBase { keepConflictDraft(rootProject) }
            saveConflict = disk == nil ? .removed : .changed
            return false
        }
        return true
    }

    private func keepConflictDraft(_ snapshot: Project) {
        do {
            try store.conflicts.keep(snapshot, for: conflictOwner) { item in
                item.kind == .image ? library.photoRevision(item.fileName) : library.waveformSource(item)?.fileIdentity
            }
            if conflictBackupFailed { conflictBackupFailed = false }
        } catch {
            conflictBackupFailed = true
        }
    }

    private func clearConflictDraft() {
        store.conflicts.clear(conflictOwner)
        if conflictBackupFailed { conflictBackupFailed = false }
    }

    /// Saves now if anything changed since the last save (not during a drag: its end saves).
    @discardableResult
    func saveNow() -> Bool {
        cancelSave()
        guard !exportOnly, !retired, dragStart == nil else { return false }
        let snapshot = rootProject
        let disk = saved
        if snapshot == disk {
            voiceOverRecovery.committed(snapshot)
            saveBase = snapshot
        } else if snapshot != saveBase {
            guard disk == saveBase else {
                keepConflictDraft(snapshot)
                saveConflict = disk == nil ? .removed : .changed
                if disk == nil, store.contains(snapshot.id) {
                    message = "Couldn’t read the saved project. Restore the file or save your edits as a copy."
                }
                return false
            }
            do {
                try store.saveChanges(snapshot, from: saveBase)
                voiceOverRecovery.committed(snapshot)
                saveBase = snapshot
                versionKeeper.projectSaved(snapshot)
                store.thumbnailer.schedule(self)
            } catch ProjectStore.Failure.changed {
                keepConflictDraft(snapshot)
                saveConflict = saved == nil ? .removed : .changed
                return false
            } catch {
                message = EditorModel.isOutOfSpace(error) ? "Couldn't save the project: the storage is full."
                    : "Couldn't save the project."
                return false
            }
        }
        if !pendingImports.isEmpty, snapshot == saveBase {
            let folder = library.folder
            pendingImports.removeAll { $0.retire(saved: snapshot, media: folder) }
        }
        clearConflictDraft()
        if saveConflict != nil { saveConflict = nil }
        return true
    }

    /// Session exit only. Backgrounding temporarily closes playback but still
    /// owns this editor, its unsaved recordings and its undo stack.
    func retire() {
        guard !retired else { return }
        retired = true
        galleryImport.cancel()
        for task in reverseProgress.jobs.values { task.cancel() }
        showScopes([])
        cancelSave()
        player.pause()
        sourcePlayback?.stop()
        speakerAudition.stop()
        if audioAnalysis.job == .remix { audioAnalysis.cancel() }
        cancelHighlights()
        cancelCaptions()
        cancelAnalysis()
    }

    // MARK: Helpers

    /// Where new media goes: a video or picture on the lowest video track that isn't locked, a sound on the first
    /// audio track that isn't.
    /// The first unlocked track that takes this kind of media; `preferring` instead when it is one of those.
    private static func track(for kind: MediaKind, in project: Project, preferring wanted: UUID? = nil) -> UUID? {
        let tracks = kind == .audio ? project.audioTracks : project.videoTracks
        if let wanted, let track = tracks.first(where: { $0.id == wanted }), !track.locked { return track.id }
        return tracks.first(where: { !$0.locked })?.id
    }

    private static func lockedMessage(_ kind: MediaKind) -> String {
        kind == .audio ? "Every audio track is locked." : "Every video track is locked."
    }

    /// The length a media item gets when it is first placed on the timeline (as `Project.insert` gives it).
    private static func length(of item: MediaItem, in project: Project) -> Time {
        let rate = project.settings.frameRate
        return max(rate.frame, rate.floor(item.kind == .image || item.kind == .title ? Project.stillDuration : item.duration))
    }

    /// The first place at or after `time` where a clip of this length fits on the track.
    private static func freeStart(on track: Track, from time: Time, length: Time) -> Time {
        var start = time
        for clip in track.clips where clip.end > start {
            if clip.start - start >= length { break }
            start = clip.end
        }
        return start
    }

    private static func isDrawable(_ clip: Clip) -> Bool {
        let t = clip.transform
        return clip.volume.isFinite && clip.opacity.isFinite
            && t.x.isFinite && t.y.isFinite && t.scale.isFinite && t.rotation.isFinite
    }

    static func isOutOfSpace(_ error: Error) -> Bool {
        ExportError.isStorageFull(error)
    }

    /// The project's name without what a file name can't hold.
    static func fileName(for name: String) -> String {
        // "/" and ":" can't be in a file name here; the others can't on Windows, where the video may well end up.
        let unwanted = "/\\:*?\"<>|".unicodeScalars
        var cleaned = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: cleaned.append(" ")
            default: cleaned.append(unwanted.contains(scalar) ? " " : scalar)
            }
        }
        var stem = String(String(cleaned).split(separator: " ").joined(separator: " ").prefix(60))
        // A file name holds 255 bytes, and one character can be many.
        while stem.utf8.count > 180 { stem.removeLast() }
        stem = stem.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return stem.isEmpty ? "Video" : stem
    }
}
