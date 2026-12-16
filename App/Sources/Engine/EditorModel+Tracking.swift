import AVFoundation
import CoreImage
import EditorCore
import Foundation

// Stabilisation, tracking, blurring faces and auto reframe. Each reads the clip's frames in the background with
// Apple's Vision (App/Sources/Engine/Analysis), one analysis at a time; screens observe `model.analysis`
// (`kind`, `fraction`, `clipID`) for a bar and call `cancelAnalysis()` to stop. The result goes on the clip as one
// undo step. Each returns false, with `message` saying why (no message when cancelled), when nothing changed.
//
// Everything is in the clip's media time, so splitting, trimming and speed changes keep working. Track after
// stabilising: tracking reads the unsteadied frames and places its keyframes in the steadied picture, so a clip
// stabilised (or re-stabilised) after tracking needs tracking again.
extension EditorModel {
    /// How the analyses' frames are made small and upright.
    static let analysisContext = CIContext(options: [.cacheIntermediates: false])

    /// The longer side, in pixels, of the frames each analysis reads.
    private static func readingSize(_ kind: AnalysisKind) -> CGFloat {
        switch kind {
        case .stabilize: return 480
        case .track: return 640
        case .faces: return 960
        case .reframe: return 512
        case .scenes: return SceneAnalysis.readingSize
        }
    }

    // MARK: Stabilisation

    /// What the screens show about a clip's stabilisation.
    struct StabilizationInfo {
        var stabilization: Stabilization
        /// The zoom the analysis needs to hide every edge at these settings (before the zoom limit).
        var neededZoom: Double
        /// Some frames show an edge at the zoom in use.
        var edgesShow: Bool
        /// The clip plays media its analysis doesn't cover (trimmed longer): offer `stabilize` again.
        var needsAnalysis: Bool
        /// The analysis file was found (false: the clip is drawn unsteadied until it is analysed again).
        var isAnalysed: Bool
    }

    func stabilizationInfo(_ clipID: UUID) -> StabilizationInfo? {
        guard let s = project.clip(clipID)?.stabilization else { return nil }
        let solution = StabilizationLibrary.shared.solution(for: s)
        let needed = solution?.zoom ?? 1
        return StabilizationInfo(stabilization: s, neededZoom: needed,
                                 edgesShow: (solution?.edgesShow ?? false) || s.crop + 1e-6 < needed,
                                 needsAnalysis: project.stabilizationNeedsAnalysis(clipID), isAnalysed: solution != nil)
    }

    /// Steadies a video clip: analyses its picture's motion (reusing an analysis of the same file that covers it)
    /// and stabilises it with these settings and auto-scale. One undo step ("Stabilise").
    @MainActor
    @discardableResult
    func stabilize(_ clipID: UUID, smoothness: Double = Stabilization.defaultSmoothness,
                   mode: StabilizationMode = .smooth) async -> Bool {
        guard let clip = project.clip(clipID), let item = project.mediaItem(clip.mediaID), item.kind == .video else {
            message = "Only video clips can be stabilised."
            return false
        }
        // A second either side, so a small trim later needs no new analysis.
        let handle = Time(seconds: 1)
        let range = TimeRange(start: max(.zero, clip.sourceStart - handle),
                              end: min(item.duration, clip.sourceRange.end + handle))
        let mediaID = item.id
        let folder = analysisFolder
        let analysis: MotionAnalysis
        if let entry = library.entry(mediaID), let revision = entry.fileIdentity,
           entry.asset.url.standardizedFileURL == library.url(item).standardizedFileURL,
           let known = StabilizationLibrary.shared.analysis(of: mediaID, covering: clip.sourceRange,
                                                            in: folder, revision: revision) {
            let current = await MediaFileIdentity.read(library.url(item))
            guard !Task.isCancelled, !isGone else { return false }
            guard !isDragging, current == revision, library.entry(mediaID)?.asset === entry.asset,
                  project.clip(clipID) == clip, project.mediaItem(mediaID)?.fileName == item.fileName else {
                message = "The clip or recording changed. Run Stabilise again."
                return false
            }
            analysis = known
        } else {
            guard let made = await analyse(.stabilize, clipID: clipID, work: { (reader, report) -> MotionAnalysis in
                let measured = try VisionAnalysis.measureMotion(reader, mediaID: mediaID, range: range, progress: report)
                guard !measured.times.isEmpty else { throw FrameReader.Failure.unreadable }
                try Task.checkCancellation()
                try StabilizationLibrary.shared.save(measured, in: folder, revision: reader.revision)
                return measured
            }) else { return false }
            analysis = made
        }
        var s = Stabilization(analysisID: analysis.id, clipID: clipID, sourceRange: analysis.sourceRange, mode: mode,
                              smoothness: smoothness).clamped
        s.crop = StabilizationLibrary.shared.solution(for: s)?.zoom ?? 1
        let done = edit("Stabilise") { try $0.setStabilization(s, of: clipID) }
        if !done { message = "Couldn't stabilise the clip." }
        return done
    }

    /// Changes a stabilised clip's settings (smoothness, mode, auto-scale, crop, zoom limit) without analysing it
    /// again; with auto-scale the zoom follows. One undo step ("Stabilisation"); inside `beginDrag`/`endDrag` for
    /// a slider.
    func adjustStabilization(_ clipID: UUID, _ change: (inout Stabilization) -> Void) {
        guard var s = project.clip(clipID)?.stabilization else { return }
        change(&s)
        s = s.clamped
        if s.autoScale, let solution = StabilizationLibrary.shared.solution(for: s) { s.crop = solution.zoom }
        edit("Stabilisation") { try $0.setStabilization(s, of: clipID) }
    }

    /// One undo step ("Remove stabilisation"). The analysis file stays, so undo brings it back as it was.
    func removeStabilization(_ clipID: UUID) {
        edit("Remove stabilisation") { try $0.setStabilization(nil, of: clipID) }
    }

    /// Stops the analysis going on (stabilisation, tracking, faces or reframing): nothing changes.
    func cancelAnalysis() {
        analysis.cancel()
    }

    // MARK: Tracking

    /// Makes a mask follow what it covers: tracked from the playhead (or `time`, a timeline time inside the clip)
    /// to the clip's end and, with `backwards`, to its start. Draw a rectangle mask over the thing first. Keyframes
    /// on the mask's position (and size, with `followSize`). One undo step ("Track mask").
    @MainActor
    @discardableResult
    func trackMask(clipID: UUID, maskID: UUID, from time: Time? = nil, backwards: Bool = true,
                   followSize: Bool = true) async -> Bool {
        guard let path = await trackedPath(of: clipID, maskID: maskID, region: nil, from: time, backwards: backwards) else { return false }
        let done = edit("Track mask") { try $0.followTrack(path, withMask: maskID, in: clipID, followSize: followSize) }
        if !done { message = "Couldn't put the track on the mask." }
        return done
    }

    /// Makes a clip on a track above (a title, a sticker, another video) follow something in `targetID`: a mask
    /// of it (its keyframes when it was tracked already, else it is tracked now) or a box of its picture. The
    /// follower keeps the offset it has at the playhead (or `time`): place it first, then attach. Position
    /// keyframes on the follower, in its own media time. One undo step ("Attach to track").
    @MainActor
    @discardableResult
    func attach(clipID: UUID, toTrackOf targetID: UUID, maskID: UUID? = nil, region: PictureBox? = nil,
                from time: Time? = nil) async -> Bool {
        guard let target = project.clip(targetID), let follower = project.clip(clipID), clipID != targetID else {
            message = "Choose a clip to follow and another clip to attach to it."
            return false
        }
        let anchor = time ?? player.time
        var path: TrackedPath?
        if let maskID, let mask = target.masks.first(where: { $0.id == maskID }),
           mask.centerX.isAnimated || mask.centerY.isAnimated {
            path = project.maskPath(maskID, in: targetID, step: project.settings.frameRate.frame.scaled(by: target.speed))
        } else if maskID != nil || region != nil {
            path = await trackedPath(of: targetID, maskID: maskID, region: region, from: anchor, backwards: true)
        } else {
            message = "Choose what to follow: draw a box or a mask over it."
            return false
        }
        guard let path else { return false }
        guard project.clip(clipID) == follower, project.clip(targetID) == target else {
            message = "A clip changed. Attach the track again."
            return false
        }
        let done = edit("Attach to track") { try $0.attach(clipID, to: path, of: targetID, anchor: anchor) }
        if !done { message = "The two clips don't play at the same time where the track is." }
        return done
    }

    /// Hides every face in a video clip: faces found about 15 times a second, joined into one path per face, each
    /// covered by a blurred (or pixelated) ellipse mask that follows it and shows only while the face is there.
    /// One undo step ("Blur faces").
    @MainActor
    @discardableResult
    func blurFaces(clipID: UUID, mode: MaskMode = .blur, amount: Double = Mask.defaultAmount) async -> Bool {
        guard let clip = project.clip(clipID) else { return false }
        let range = clip.sourceRange
        guard let frames = await analyse(.faces, clipID: clipID, work: { reader, report in
            try VisionAnalysis.detectFaces(reader, range: range, perSecond: 15, progress: report)
        }) else { return false }
        let paths = FaceTracks.link(frames).map { stabilized($0, in: clipID) }
        guard !paths.isEmpty else {
            message = "No faces were found in the clip."
            return false
        }
        let done = edit("Blur faces") { _ = try $0.addRedactionMasks(for: paths, to: clipID, mode: mode, amount: amount) }
        if !done { message = "Couldn't add the face masks." }
        return done
    }

    // MARK: Auto reframe

    /// Capture the edit and the recording, excluding unrelated media metadata
    /// that may be filled in when the project first opens.
    struct ReframeTarget: Equatable {
        let clip: Clip
        let trackID: UUID
        let sequence: [UUID]
        let selection: UUID?
        let settings: ProjectSettings
        let source: URL
        let width: Int
        let height: Int
        let duration: Time
    }

    /// Read-only eligibility snapshot shared with the command palette.
    func reframeTarget(_ id: UUID) -> ReframeTarget? {
        let view = project
        guard let location = view.locate(id) else { return nil }
        let track = view.tracks[location.track]
        let clip = track.clips[location.clip]
        guard !track.locked, track.kind == .video, let item = view.mediaItem(clip.mediaID),
              item.kind == .video, !item.fileName.isEmpty else { return nil }
        return ReframeTarget(clip: clip, trackID: track.id, sequence: timelinePath, selection: selection,
                             settings: view.settings, source: library.url(item).standardizedFileURL,
                             width: item.width, height: item.height, duration: item.duration)
    }

    /// Optional zoom targets the face height as a fraction of the frame (0.2…0.9).
    /// Position-only reframing retains existing scale animation.
    @MainActor
    @discardableResult
    func autoReframe(clipID: UUID, smoothness: Double = 50, zoom: Double? = nil) async -> Bool {
        guard !Task.isCancelled, !isGone else { return false }
        guard !isDragging, let target = reframeTarget(clipID) else {
            message = "Choose a video clip on an unlocked track."
            return false
        }
        let range = target.clip.sourceRange
        guard let result = await analyse(.reframe, clipID: clipID, work: { reader, report in
            let subject = try VisionAnalysis.findSubject(reader, range: range, perSecond: 8, progress: report)
            return (subject, reader.asset)
        }), !Task.isCancelled else { return false }
        guard let current = library.entry(target.clip.mediaID), current.asset === result.1,
              current.asset.url.standardizedFileURL == target.source else {
            message = "The recording changed. Run Auto Reframe again."
            return false
        }
        return applyReframe(result.0, to: target, smoothness: smoothness, zoom: zoom)
    }

    @MainActor
    @discardableResult
    func applyReframe(_ found: TrackedPath, to target: ReframeTarget, smoothness: Double, zoom: Double?) -> Bool {
        guard !Task.isCancelled, !isGone else { return false }
        let clip = target.clip
        guard !isDragging, reframeTarget(clip.id) == target else {
            message = "The clip or track changed. Run Auto Reframe again."
            return false
        }
        var subject = stabilized(found, in: clip.id)
        if let zoom {
            // Vision's saliency fallback reports a point with no size. Feeding
            // these points to the scale smoother can force a spurious 4× zoom.
            let range = clip.sourceRange
            subject = TrackedPath(subject.samples.filter {
                (range.start...range.end).contains($0.time) && $0.box.width > 0 && $0.box.height > 0
            })
            guard zoom.isFinite, !subject.isEmpty else {
                message = "No face size was detected. Turn off zoom to reframe position only."
                return false
            }
        }
        let done = edit("Auto reframe") {
            try $0.autoReframe(clip.id, subject: subject, smoothness: smoothness, zoom: zoom)
        }
        if !done { message = "Couldn't reframe the clip." }
        return done
    }

    // MARK: Helpers

    /// The project's folder of analysis files.
    var analysisFolder: URL {
        store.folder(project.id).appendingPathComponent(StabilizationLibrary.folderName, isDirectory: true)
    }

    /// A box (a mask's, or `region`) of a clip's picture tracked from a timeline time, in the steadied picture.
    @MainActor
    private func trackedPath(of clipID: UUID, maskID: UUID?, region: PictureBox?, from time: Time?,
                             backwards: Bool) async -> TrackedPath? {
        guard let clip = project.clip(clipID) else { return nil }
        guard !clip.freeze, let window = TrackingWindow(clip: clip, at: time ?? player.time) else {
            message = "Choose a moving video clip to track."
            return nil
        }
        let sourceTime = window.source
        var box: PictureBox
        if let region {
            box = region
        } else if let maskID, let mask = clip.masks.first(where: { $0.id == maskID }) {
            box = PictureBox(centerX: mask.value(.centerX, at: sourceTime), centerY: mask.value(.centerY, at: sourceTime),
                             width: mask.value(.width, at: sourceTime), height: mask.value(.height, at: sourceTime))
        } else {
            message = "Choose what to track: draw a box or a mask over it."
            return nil
        }
        // Tracked in the frames as they are in the file.
        if let s = clip.stabilization, let solution = StabilizationLibrary.shared.solution(for: s) {
            box = solution.unstabilized(box, at: sourceTime, zoom: s.crop)
        }
        let start = box
        guard let path = await analyse(.track, clipID: clipID, work: { reader, report in
            try VisionAnalysis.track(reader, box: start, window: window, backwards: backwards, progress: report)
        }) else { return nil }
        guard path.samples.count > 1 else {
            message = "Couldn't follow it: try a larger box around something with clear edges."
            return nil
        }
        return stabilized(path, in: clipID)
    }

    /// A path found in a clip's file frames, moved into its steadied picture (unchanged when not stabilised).
    func stabilized(_ path: TrackedPath, in clipID: UUID) -> TrackedPath {
        guard let s = project.clip(clipID)?.stabilization, let solution = StabilizationLibrary.shared.solution(for: s) else { return path }
        return path.mapped { solution.stabilized($0.box, at: $0.time, zoom: s.crop) }
    }

    /// Runs one analysis of a video clip's frames in the background, with progress and cancelling. nil (with
    /// `message`, except when cancelled) when it didn't finish. Waits for a drag to end before giving the result.
    @MainActor
    func analyse<T>(_ kind: AnalysisKind, clipID: UUID,
                            work: @escaping (FrameReader, @escaping (Double) -> Void) throws -> T) async -> T? {
        let progress = analysis
        guard progress.begin(kind, clipID: clipID) else {
            message = "Another analysis is going on. Wait for it or cancel it first."
            return nil
        }
        defer { progress.end() }
        guard let clip = project.clip(clipID), let item = project.mediaItem(clip.mediaID), item.kind == .video else {
            message = "Only video clips can be analysed."
            return nil
        }
        let sequence = timelinePath
        let source = library.url(item)
        let changed = "The clip or recording changed. Run the analysis again."
        // Opening, reading and waiting for a drag can each span a relink or an edit.
        await open()
        guard !Task.isCancelled, !progress.isCancelled, !isGone else { return nil }
        guard timelinePath == sequence, project.clip(clipID) == clip,
              project.mediaItem(item.id)?.fileName == item.fileName,
              library.entry(item.id)?.asset.url.standardizedFileURL == source.standardizedFileURL else {
            message = changed
            return nil
        }
        let reader: FrameReader
        do {
            reader = try FrameReader.make(for: item, library: library, longSide: EditorModel.readingSize(kind),
                                          context: EditorModel.analysisContext)
        } catch {
            message = (error as? LocalizedError)?.errorDescription ?? "Couldn't read the clip's video."
            return nil
        }
        let report = progress.reporter()
        let job = Task.detached(priority: .userInitiated) { () -> Result<T, Error> in
            Result { try work(reader, report) }
        }
        progress.attach { job.cancel() }
        let outcome = await job.value
        guard !progress.isCancelled else { return nil }
        switch outcome {
        case .failure(let error):
            if !(error is CancellationError) {
                message = (error as? LocalizedError)?.errorDescription ?? "The analysis failed: \(error.localizedDescription)"
            }
            return nil
        case .success(let value):
            // A drag takes every change into its own undo step: the result waits for its end.
            while isDragging {
                guard !progress.isCancelled, !isGone else { return nil }
                do { try await Task.sleep(nanoseconds: 100_000_000) }
                catch { return nil }
            }
            let revision = await MediaFileIdentity.read(source)
            guard !Task.isCancelled, !isGone, !progress.isCancelled else { return nil }
            guard !isDragging, timelinePath == sequence, project.clip(clipID) == clip,
                  project.mediaItem(item.id)?.fileName == item.fileName,
                  library.entry(item.id)?.asset === reader.asset, revision == reader.revision else {
                message = changed
                return nil
            }
            return value
        }
    }
}
