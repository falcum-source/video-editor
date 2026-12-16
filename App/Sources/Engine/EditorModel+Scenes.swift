import AVFoundation
import EditorCore
import Foundation

// Scene edit detection (as in Premiere): finds the cuts between shots in a video and splits the clip there (its
// linked sound too), puts markers there, makes a subclip of each shot in a new bin of the Project panel, or lists
// the shots of a media item for the source viewer. The file is read
// small in the background (Analysis/SceneAnalysis.swift) with the shared analysis bar (`model.analysis`, kind
// `.scenes`; `cancelAnalysis()` stops it); what it found is kept per media file, so a new sensitivity is decided at
// once (`sceneCuts`, `sceneShots`). Core: SceneDetection.swift. docs/effects-and-keyframes.md, "Scene edit
// detection".
extension EditorModel {
    // MARK: Clips

    /// Finds the cuts in a video clip and splits it at each (with `split`), puts a timeline marker at each (with
    /// `markers`) and/or makes a subclip of each shot the clip plays in a new bin, "<media> shots", next to its
    /// media in the Project panel (with `subclips`). One undo step ("Scene edit detection", "Add scene markers",
    /// "Make subclips from shots"). False, with `message` saying why (none when cancelled), when nothing changed,
    /// e.g. no cut was found.
    @MainActor
    @discardableResult
    func detectScenes(in clipID: UUID, settings: SceneDetectionSettings = .standard, split: Bool = true,
                      markers: Bool = false, subclips: Bool = false) async -> Bool {
        guard !Task.isCancelled, split || markers || subclips else { return false }
        guard let clip = project.clip(clipID), let item = project.mediaItem(clip.mediaID), item.kind == .video,
              !clip.freeze else {
            message = "Scene edit detection works on video clips."
            return false
        }
        // A second either side, so a later trim needs no new reading.
        let handle = Time(seconds: 1)
        let wanted = TimeRange(start: max(.zero, clip.sourceStart - handle),
                               end: min(item.duration, clip.sourceRange.end + handle))
        guard await sceneSignal(of: item, clip: clip, covering: wanted) != nil else { return false }
        // The clip may have changed while it was read (the result waits for a drag to end).
        guard let mediaCuts = sceneMediaCuts(in: clipID, settings: settings) else { return false }
        guard !project.sceneCutTimes(in: clipID, cuts: mediaCuts).isEmpty else {
            message = "No scene changes were found in the clip."
            return false
        }
        let shots = subclips ? (sceneMediaShots(in: clipID, settings: settings) ?? []) : []
        let mediaID = item.id, binName = EditorModel.shotBinName(item.name)
        let name = split ? "Scene edit detection" : markers ? "Add scene markers" : "Make subclips from shots"
        guard !Task.isCancelled else { return false }
        let done = edit(name) { p in
            if markers { try p.addSceneMarkers(for: clipID, cuts: mediaCuts) }
            if split { try p.splitAtSceneCuts(clipID, cuts: mediaCuts) }
            if shots.count > 1 { _ = try p.makeSubclips(of: mediaID, ranges: shots, inNewBin: binName, addedAt: Date()) }
        }
        if !done { message = split ? "Couldn't cut the clip at its scene changes." : "Couldn't use the clip's scene changes." }
        return done
    }

    /// The cuts already found in a clip's media, as timeline times inside the clip, for these settings: for drawing
    /// them while a sensitivity slider moves. nil when its media hasn't been read over the clip (call
    /// `detectScenes` or `analyseScenes`).
    func sceneCuts(in clipID: UUID, settings: SceneDetectionSettings = .standard) -> [Time]? {
        guard let cuts = sceneMediaCuts(in: clipID, settings: settings) else { return nil }
        return project.sceneCutTimes(in: clipID, cuts: cuts)
    }

    /// Reads a video clip's media for scene changes without changing anything (for a dialog that shows the cuts
    /// before applying them). True when `sceneCuts` can answer for it.
    @MainActor
    @discardableResult
    func analyseScenes(in clipID: UUID) async -> Bool {
        guard let clip = project.clip(clipID), let item = project.mediaItem(clip.mediaID), item.kind == .video else {
            message = "Scene edit detection works on video clips."
            return false
        }
        let handle = Time(seconds: 1)
        let wanted = TimeRange(start: max(.zero, clip.sourceStart - handle),
                               end: min(item.duration, clip.sourceRange.end + handle))
        return await sceneSignal(of: item, clip: clip, covering: wanted) != nil
    }

    /// The shots in the part of its media a clip plays, in media time, back to back; nil when not read yet.
    private func sceneMediaShots(in clipID: UUID, settings: SceneDetectionSettings) -> [TimeRange]? {
        guard let clip = project.clip(clipID),
              let signal = SceneLibrary.shared.signal(for: clip.mediaID, in: analysisFolder),
              signal.covers(clip.sourceRange) else { return nil }
        return signal.shots(settings, in: clip.sourceRange)
    }

    /// Media times of the cuts in the part of its media a clip plays; nil when not read yet.
    private func sceneMediaCuts(in clipID: UUID, settings: SceneDetectionSettings) -> [Time]? {
        guard let clip = project.clip(clipID),
              let signal = SceneLibrary.shared.signal(for: clip.mediaID, in: analysisFolder),
              signal.covers(clip.sourceRange) else { return nil }
        return signal.cuts(settings, in: clip.sourceRange).map(\.time)
    }

    // MARK: Media items (source viewer)

    /// The shots of a whole video media item, in its own time, back to back (one shot when there is no cut).
    /// Reads it the first time. nil, with `message` (none when cancelled), when it couldn't.
    @MainActor
    func detectScenes(inMedia mediaID: UUID, settings: SceneDetectionSettings = .standard) async -> [TimeRange]? {
        guard let item = project.mediaItem(mediaID), item.kind == .video else {
            message = "Scene edit detection works on videos."
            return nil
        }
        guard let signal = await sceneSignal(of: item, clip: nil, covering: TimeRange(start: .zero, duration: item.duration)) else { return nil }
        return signal.shots(settings, in: TimeRange(start: .zero, duration: item.duration))
    }

    /// The shots of a media item already read (all of it), for these settings; nil when it hasn't been.
    func sceneShots(inMedia mediaID: UUID, settings: SceneDetectionSettings = .standard) -> [TimeRange]? {
        guard let item = project.mediaItem(mediaID),
              let signal = SceneLibrary.shared.signal(for: mediaID, in: analysisFolder) else { return nil }
        let whole = TimeRange(start: .zero, duration: item.duration)
        guard signal.covers(whole) else { return nil }
        return signal.shots(settings, in: whole)
    }

    /// Marks one shot of a media item in and out (its source marks), so Insert or Overwrite (`edit.insert`,
    /// `edit.overwrite`) puts just that shot on the timeline: the subclip of Premiere's scene detection. One undo
    /// step ("Mark shot").
    @discardableResult
    func markShot(_ shot: TimeRange, of mediaID: UUID) -> Bool {
        edit("Mark shot") { p in
            try p.setSourceOut(mediaID, nil)
            try p.setSourceIn(mediaID, shot.start)
            try p.setSourceOut(mediaID, shot.end)
        }
    }

    /// Finds the shots of a whole video media item (reading it the first time) and makes a subclip of each, named
    /// "<media> shot 1", "… shot 2", in a new bin "<media> shots" next to the media in the Project panel. One undo
    /// step ("Make subclips from shots"). nil, with `message` (none when cancelled), when it couldn't or the video
    /// is one shot.
    @MainActor
    @discardableResult
    func makeShotSubclips(of mediaID: UUID, settings: SceneDetectionSettings = .standard)
        async -> (bin: UUID?, subclips: [UUID])? {
        guard let shots = await detectScenes(inMedia: mediaID, settings: settings) else { return nil }
        guard !Task.isCancelled else { return nil }
        return makeShotSubclips(of: mediaID, shots: shots)
    }

    /// Makes a subclip of each shot (`detectScenes(inMedia:)` or `sceneShots(inMedia:)`, perhaps fewer after the
    /// user picked some) in a new bin "<media> shots". One undo step ("Make subclips from shots"). nil, with
    /// `message`, when there are fewer than two shots or none fits the media.
    @discardableResult
    func makeShotSubclips(of mediaID: UUID, shots: [TimeRange]) -> (bin: UUID?, subclips: [UUID])? {
        guard let item = rootProject.mediaItem(mediaID), item.kind == .video else {
            message = "Scene edit detection works on videos."
            return nil
        }
        guard shots.count > 1 else {
            message = "No scene changes were found in the video."
            return nil
        }
        var made: (bin: UUID?, subclips: [UUID])?
        let now = Date()
        let done = editProject("Make subclips from shots") { p in
            made = try p.makeSubclips(of: mediaID, ranges: shots, inNewBin: EditorModel.shotBinName(item.name), addedAt: now)
        }
        guard done, let made, !made.subclips.isEmpty else {
            message = "Couldn't make subclips of the shots."
            return nil
        }
        return made
    }

    /// The bin scene detection puts a video's shots in.
    static func shotBinName(_ mediaName: String) -> String { "\(mediaName) shots" }

    // MARK: Reading

    /// The scene signal of a media file covering `wanted`: the one kept, else read now in the background (with the
    /// analysis bar for the clip or media item) over `wanted` and whatever was read before, and kept. Waits for a drag to end
    /// before answering. nil, with `message` except when cancelled, when it couldn't.
    @MainActor
    private func sceneSignal(of item: MediaItem, clip: Clip?, covering wanted: TimeRange) async -> SceneSignal? {
        let request = SceneRead(sequence: timelinePath, clip: clip, item: item)
        guard !Task.isCancelled, !isGone, !isDragging, request.matches(project, sequence: timelinePath) else { return nil }
        let mediaID = item.id
        let folder = analysisFolder
        let known = SceneLibrary.shared.signal(for: mediaID, in: folder)
        if let known, known.covers(wanted) { return Task.isCancelled ? nil : known }
        var range = wanted
        if let known {
            range = TimeRange(start: min(known.range.start, wanted.start), end: max(known.range.end, wanted.end))
        }
        let progress = analysis
        guard progress.begin(.scenes, clipID: clip?.id ?? mediaID) else {
            message = "Another analysis is going on. Wait for it or cancel it first."
            return nil
        }
        defer { progress.end() }
        await open()
        guard !Task.isCancelled, !progress.isCancelled, !isGone,
              request.matches(project, sequence: timelinePath) else { return nil }
        guard library.entry(mediaID)?.asset.url.standardizedFileURL == library.url(item).standardizedFileURL else {
            message = "Couldn't open the recording for scene detection."
            return nil
        }
        range = TimeRange(start: max(.zero, range.start), end: min(item.duration, range.end))
        let reader: FrameReader
        do {
            reader = try FrameReader.make(for: item, library: library, longSide: SceneAnalysis.readingSize,
                                          context: EditorModel.analysisContext)
        } catch {
            message = (error as? LocalizedError)?.errorDescription ?? "Couldn't read the video."
            return nil
        }
        let report = progress.reporter()
        let readRange = range
        let job = Task.detached(priority: .userInitiated) { () -> Result<(SceneSignal, Data), Error> in
            Result {
                let signal = try SceneAnalysis.read(reader, mediaID: mediaID, range: readRange, progress: report)
                try Task.checkCancellation()
                // Several hundred thousand samples on an hour of Replay footage.
                return (signal, try JSONEncoder().encode(signal))
            }
        }
        progress.attach { job.cancel() }
        let outcome = await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
        guard !Task.isCancelled, !progress.isCancelled, !isGone else { return nil }
        switch outcome {
        case .failure(let error):
            if !(error is CancellationError) {
                message = (error as? LocalizedError)?.errorDescription ?? "Scene detection failed: \(error.localizedDescription)"
            }
            return nil
        case .success(let result):
            let (signal, data) = result
            guard await SceneRead.ready(dragging: { isDragging }, stopped: { isGone || progress.isCancelled }) else {
                return nil
            }
            let revision = await MediaFileIdentity.read(library.url(item))
            guard !Task.isCancelled, !progress.isCancelled, !isGone, !isDragging,
                  request.matches(project, sequence: timelinePath), revision == reader.revision,
                  library.entry(mediaID)?.asset === reader.asset else { return nil }
            // Keep the in-memory signal even if the cache file cannot be written.
            try? SceneLibrary.shared.save(signal, in: folder, encoded: data)
            return signal
        }
    }
}
