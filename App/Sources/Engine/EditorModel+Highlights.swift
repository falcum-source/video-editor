import AVFoundation
import Combine
import EditorCore
import Foundation

// "Find highlights" for long gameplay recordings, on the device (Core: Highlights.swift; docs/effects-and-keyframes.md,
// "Find highlights"). A media file is read once in the background (`highlightProgress` shows it; `cancelHighlights()`
// stops it): its sound streams (the game, and the microphone when it is a stream of its own), the picture only when a
// region such as the kill feed is watched (or `readPicture`), the motion of a file already read for scene detection
// for free. What was read is kept per file (`HighlightLibrary`), so changing the settings, the weights or the
// transcript afterwards picks again at once (`highlights(inMedia:options:)`). Using them (markers, subclips in a
// "Highlights" bin, a new sequence) is one undo step each.

/// How far reading a recording for highlights has got, for the screens: observe `model.highlightProgress`. Used
/// from the main thread.
final class HighlightProgress: ObservableObject {
    enum Phase: String {
        case sound, voice, picture, ranking

        var title: String {
            switch self {
            case .sound: return "Listening for action"
            case .voice: return "Listening to your voice"
            case .picture: return "Watching the picture"
            case .ranking: return "Ranking moments"
            }
        }
    }

    /// What is being read; nil when nothing is.
    @Published private(set) var phase: Phase? = nil
    /// 0…1 over the whole reading.
    @Published private(set) var fraction: Double = 0
    /// The media file being read.
    @Published private(set) var mediaID: UUID? = nil

    var isRunning: Bool { mediaID != nil }
    private(set) var flag = AnalysisCancelFlag()
    private var stopJob: (() -> Void)?
    private var run = 0

    func begin(_ mediaID: UUID) -> Bool {
        guard self.mediaID == nil else { return false }
        run += 1
        flag = AnalysisCancelFlag()
        fraction = 0
        phase = nil
        self.mediaID = mediaID
        return true
    }

    func setPhase(_ phase: Phase) { self.phase = phase }

    /// A reporter for the part `from…to` of the whole bar, callable from any thread.
    func reporter(from: Double, to: Double) -> (Double) -> Void {
        let run = self.run
        return { [weak self] value in
            DispatchQueue.main.async {
                guard let self, self.mediaID != nil, self.run == run else { return }
                let next = min(1, max(self.fraction, from + (to - from) * min(max(value, 0), 1)))
                if next - self.fraction >= 0.004 || next >= 1 { self.fraction = next }
            }
        }
    }

    /// The running job's way to be stopped (at once when cancelled before).
    func attach(cancel: @escaping () -> Void) {
        stopJob = cancel
        if flag.isCancelled { cancel() }
    }

    var isCancelled: Bool { flag.isCancelled }

    func cancel() {
        guard mediaID != nil else { return }
        flag.cancel()
        stopJob?()
    }

    func end() {
        stopJob = nil
        mediaID = nil
        phase = nil
        fraction = 0
    }
}

/// One decision about exactly one set of unsanitized source ranges. No
/// persistent exemption, no effect on recording reviews for rendering.
final class HighlightOriginalReview {
    enum Destination { case subclips, sequence(crossfade: Time) }
    fileprivate weak var owner: EditorModel?
    fileprivate let project: Project
    fileprivate let context: HighlightContext
    fileprivate let original: MediaFileIdentity
    fileprivate let highlights: [Highlight]
    fileprivate let destination: Destination
    fileprivate var used = false

    fileprivate init(_ owner: EditorModel, context: HighlightContext, original: MediaFileIdentity,
                     highlights: [Highlight], destination: Destination) {
        self.owner = owner
        self.project = owner.rootProject
        self.context = context
        self.original = original
        self.highlights = highlights
        self.destination = destination
    }
}

extension EditorModel {
    // MARK: Finding

    /// Reads a recording (the first time, or what the options add: another voice stream, a region) and picks its
    /// highlights, in time order, in the file's own time; only inside `within` when given. nil, with `message`
    /// (none when cancelled), when it couldn't be read; empty, with `message`, when nothing stood out.
    @MainActor
    func findHighlights(inMedia mediaID: UUID, options: HighlightOptions = HighlightOptions(),
                        within: TimeRange? = nil) async -> [Highlight]? {
        guard let item = rootProject.mediaItem(mediaID),
              let signals = await highlightSignals(of: mediaID, options: options),
              let entry = library.entry(mediaID), highlightProgress.begin(mediaID) else { return nil }
        defer { highlightProgress.end() }
        highlightProgress.setPhase(.ranking)
        let transcript = transcript(of: mediaID)
        let words = transcript?.words ?? []
        let rate = rootProject.settings.frameRate
        let found = await Task.detached(priority: .userInitiated) {
            HighlightFinder.find(options.score(signals, words: words), duration: signals.duration,
                                 settings: options.settings, within: within, frameRate: rate)
        }.value
        guard await MediaFileIdentity.read(entry.asset.url) == entry.fileIdentity,
              !Task.isCancelled, !highlightProgress.isCancelled, !isGone, !isDragging,
              library.entry(mediaID)?.asset === entry.asset, Self.sameHighlightSource(item, rootProject.mediaItem(mediaID)),
              rootProject.settings.frameRate == rate, self.transcript(of: mediaID) == transcript else { return nil }
        if found.isEmpty { message = "Nothing stood out enough. Try a lower threshold." }
        return found
    }

    /// The same for the part of its recording a clip plays (the selected clip when nil; a sound clip's or a
    /// picture's file alike).
    @MainActor
    func findHighlights(inClip clipID: UUID? = nil, options: HighlightOptions = HighlightOptions()) async -> [Highlight]? {
        guard let id = clipID ?? selection, let clip = project.clip(id), highlightsWork(on: clip.mediaID), !clip.freeze else {
            message = "Find highlights works on video and sound clips."
            return nil
        }
        guard let context = highlightContext(clip) else { return nil }
        var adjusted = options
        if adjusted.voiceStream == nil { adjusted.voiceStream = suggestedHighlightVoice(for: clip) }
        let found = await findHighlights(inMedia: clip.mediaID, options: adjusted, within: clip.sourceRange)
        guard acceptsHighlights(context) else { return nil }
        return found
    }

    func suggestedHighlightVoice(for clip: Clip) -> Int? {
        guard let item = project.mediaItem(clip.mediaID), let streams = item.audioStreams, streams.count > 1 else {
            return nil
        }
        let linked = project.linkedClips(of: clip.id).filter { $0.id != clip.id && $0.mediaID == item.id }
        let selected = clip.audioStream ?? (linked.count == 1 ? linked.first?.audioStream : nil)
        return HighlightRoute.automatic(item, count: streams.count, selected: selected,
                                         confirmed: transcripts.confirmedMicrophones[item.id] ?? [])
    }

    func highlightContext(_ clip: Clip) -> HighlightContext? {
        HighlightContext(clip: clip, in: project, path: timelinePath, transcript: transcript(of: clip.mediaID),
                         savedStreams: transcripts.sourceStreams(clip.mediaID))
    }

    func acceptsHighlights(_ context: HighlightContext) -> Bool {
        !isGone && !isDragging && !isImporting &&
            context.matches(project, path: timelinePath, transcript: transcript(of: context.media.id),
                            savedStreams: transcripts.sourceStreams(context.media.id))
    }

    /// The highlights picked again from what was read, instantly (for sliders: threshold, count, padding,
    /// weights). The transcript is looked at as it is now. nil when the file hasn't been read.
    func highlights(inMedia mediaID: UUID, options: HighlightOptions = HighlightOptions(),
                    within: TimeRange? = nil) -> [Highlight]? {
        guard let item = rootProject.mediaItem(mediaID), let scores = highlightScores(inMedia: mediaID, options: options)
        else { return nil }
        return HighlightFinder.find(scores, duration: item.duration, settings: options.settings, within: within,
                                    frameRate: rootProject.settings.frameRate)
    }

    /// The score of every second of a file already read, with each cue's part (for drawing a curve under the
    /// source viewer); nil when it hasn't been read.
    func highlightScores(inMedia mediaID: UUID, options: HighlightOptions = HighlightOptions()) -> HighlightScores? {
        guard let item = rootProject.mediaItem(mediaID), let entry = library.entry(mediaID),
              library.url(item).standardizedFileURL == entry.asset.url.standardizedFileURL else { return nil }
        let route = HighlightRoute(item: item, count: item.hasAudio ? entry.streams.count : 0,
                                   requested: options.voiceStream, confirmed: transcripts.confirmedMicrophones[mediaID] ?? [])
        guard options.voiceStream == nil || route != nil,
              let source = HighlightLibrary.source(entry, action: route?.action ?? 0),
              let signals = HighlightLibrary.shared.signals(for: mediaID, in: analysisFolder, source: source),
              signals.duration == item.duration,
              HighlightSoundPlan(route: route, cached: signals).matches else { return nil }
        return options.score(signals, words: transcript(of: mediaID)?.words ?? [])
    }

    /// How many sound streams a file has (for a "voice stream" picker); 0 when it has none or isn't open.
    @MainActor
    func soundStreamCount(of mediaID: UUID) async -> Int {
        await open()
        guard let entry = library.entry(mediaID) else { return 0 }
        return (try? await entry.asset.loadTracks(withMediaType: .audio).count) ?? 0
    }

    /// Stops the reading going on; it ends without changing anything.
    func cancelHighlights() { highlightProgress.cancel() }

    /// Opening a project can fill missing colour and sound metadata during a scan.
    /// These annotations don't change the source samples. A relink or a duration change does.
    static func sameHighlightSource(_ item: MediaItem, _ current: MediaItem?) -> Bool {
        HighlightContext.sameSource(item, current)
    }

    private func highlightsWork(on mediaID: UUID) -> Bool {
        guard let item = rootProject.mediaItem(mediaID) else { return false }
        return (item.kind == .video || item.kind == .audio) && item.duration > .zero
    }

    // MARK: Using them

    /// Source assemblies omit the timeline’s protections. Include aliases of
    /// the same physical recording and uses inside other nested sequences.
    func highlightSourceNeedsReview(_ mediaID: UUID) -> Bool {
        guard let item = rootProject.mediaItem(mediaID) else { return true }
        let identity = library.entry(mediaID)?.fileIdentity
        return RecordingReviews.protectedSources(rootProject).contains { source in
            if source.media == mediaID || source.name == item.fileName { return true }
            if let identity, library.entry(source.media)?.fileIdentity == identity { return true }
            return transcripts.sameRecording(id: source.media, source: source.name, candidate: item.fileName)
                || transcripts.sameRecording(id: mediaID, source: item.fileName, candidate: source.name)
        }
    }

    private func allowOriginalHighlights(_ mediaID: UUID) -> Bool {
        guard !highlightSourceNeedsReview(mediaID) else {
            message = "This recording has censored sound or tracked masks. Select its clip and open Clip actions → Find highlights to review picks before using the original. Markers keep your edits."
            return false
        }
        return !isGone
    }

    func reviewHighlightOriginal(_ highlights: [Highlight], in context: HighlightContext,
                                 destination: HighlightOriginalReview.Destination) -> HighlightOriginalReview? {
        guard !highlights.isEmpty, acceptsHighlights(context), selection == context.clip.id,
              let original = library.entry(context.media.id)?.fileIdentity,
              highlights.allSatisfy({ !$0.range.isEmpty && $0.range.start >= context.clip.sourceRange.start
                  && $0.range.end <= context.clip.sourceRange.end }) else { return nil }
        return HighlightOriginalReview(self, context: context, original: original,
                                       highlights: highlights, destination: destination)
    }

    /// Called only by the explicit decision in Find highlights. Re-read the
    /// source after the dialog, and bind the edit to the exact reviewed picks.
    @MainActor
    func confirmHighlightOriginal(_ review: HighlightOriginalReview,
                                  stillCurrent: () -> Bool = { true }) async -> Bool {
        guard !review.used, review.owner === self else { return false }
        review.used = true
        let context = review.context, id = context.media.id
        guard let entry = library.entry(id), entry.fileIdentity == review.original else { return false }
        if context.transcript != nil {
            do { try await transcripts.checkForAudition(id) } catch { return false }
        }
        guard await MediaFileIdentity.read(entry.asset.url) == review.original,
              !Task.isCancelled, library.entry(id)?.asset === entry.asset,
              selection == context.clip.id, acceptsHighlights(context),
              rootProject == review.project, stillCurrent() else { return false }
        switch review.destination {
        case .subclips:
            return insertHighlightSubclips(review.highlights, mediaID: id) != nil
        case .sequence(let fade):
            return insertHighlightSequence(review.highlights, mediaID: id, name: nil, crossfade: fade, open: true) != nil
        }
    }

    /// Puts a marker "Highlight 1"… where each highlight starts on the timeline being edited, in the clips that
    /// play it (only `clipID` and its linked clips when given). One undo step ("Add highlight markers").
    @discardableResult
    func addHighlightMarkers(_ highlights: [Highlight], mediaID: UUID, clipID: UUID? = nil) -> Bool {
        let only = clipID.map { Set(project.linkedClips(of: $0).map(\.id) + [$0]) }
        let done = edit("Add highlight markers") { try $0.addHighlightMarkers(highlights, mediaID: mediaID, clipIDs: only) }
        if !done { message = "None of the highlights is on this timeline." }
        return done
    }

    /// A subclip of each highlight ("Highlight 1"…) in a new bin "Highlights" next to the recording in the Project
    /// panel. One undo step ("Make highlight subclips").
    @discardableResult
    func makeHighlightSubclips(_ highlights: [Highlight], mediaID: UUID) -> (bin: UUID?, subclips: [UUID])? {
        guard allowOriginalHighlights(mediaID) else { return nil }
        return insertHighlightSubclips(highlights, mediaID: mediaID)
    }

    private func insertHighlightSubclips(_ highlights: [Highlight], mediaID: UUID) -> (bin: UUID?, subclips: [UUID])? {
        var made: (bin: UUID?, subclips: [UUID])?
        let now = Date()
        let done = editProject("Make highlight subclips") { made = try $0.makeHighlightSubclips(highlights, mediaID: mediaID, addedAt: now) }
        guard done, let made else {
            message = "Couldn't make subclips of the highlights."
            return nil
        }
        return made
    }

    /// A new sequence with the highlights in the order given (by time, as found), crossfaded, in the media list
    /// to be placed or opened (`openSequence`; with `open`, opened now). Gives its id. One undo step ("Assemble
    /// highlights").
    @discardableResult
    func assembleHighlights(_ highlights: [Highlight], mediaID: UUID, name: String? = nil,
                            crossfade: Time = Time(seconds: 0.5), open: Bool = false) -> UUID? {
        guard allowOriginalHighlights(mediaID) else { return nil }
        return insertHighlightSequence(highlights, mediaID: mediaID, name: name, crossfade: crossfade, open: open)
    }

    private func insertHighlightSequence(_ highlights: [Highlight], mediaID: UUID, name: String?,
                                         crossfade: Time, open: Bool) -> UUID? {
        var made: UUID?
        let done = editProject("Assemble highlights") {
            made = try $0.assembleHighlights(highlights, mediaID: mediaID, name: name, crossfade: crossfade)
        }
        guard done, let made else {
            message = "Couldn't put the highlights in a sequence."
            return nil
        }
        if open { openSequence(made) }
        return made
    }

    // MARK: In one go (the actions)

    /// Finds the highlights in a clip and marks them ("Add Highlight Markers").
    @MainActor
    @discardableResult
    func markHighlights(inClip clipID: UUID? = nil, options: HighlightOptions = HighlightOptions()) async -> Bool {
        guard let id = clipID ?? selection, let clip = project.clip(id) else { return false }
        guard let found = await findHighlights(inClip: id, options: options), !found.isEmpty else { return false }
        return addHighlightMarkers(found, mediaID: clip.mediaID, clipID: id)
    }

    /// Finds the highlights of a recording and makes subclips of them ("Make Highlight Subclips").
    @MainActor
    @discardableResult
    func makeHighlightSubclips(ofMedia mediaID: UUID, options: HighlightOptions = HighlightOptions()) async -> Bool {
        guard allowOriginalHighlights(mediaID),
              let found = await findHighlights(inMedia: mediaID, options: options), !found.isEmpty else { return false }
        return makeHighlightSubclips(found, mediaID: mediaID) != nil
    }

    /// Finds the highlights of a recording and assembles them in a new sequence ("Assemble Highlights").
    @MainActor
    @discardableResult
    func assembleHighlights(ofMedia mediaID: UUID, options: HighlightOptions = HighlightOptions(),
                            crossfade: Time = Time(seconds: 0.5)) async -> UUID? {
        guard allowOriginalHighlights(mediaID),
              let found = await findHighlights(inMedia: mediaID, options: options), !found.isEmpty else { return nil }
        return assembleHighlights(found, mediaID: mediaID, crossfade: crossfade)
    }

    /// The recording an action works on: the one named, else the selected clip's (a picture's linked sound has
    /// the same file).
    func highlightMedia(_ argument: ActionArgument?) -> UUID? {
        if let id = argument?.id, highlightsWork(on: id) { return id }
        guard argument?.id == nil, let clip = selectedClip, !clip.freeze, highlightsWork(on: clip.mediaID) else { return nil }
        return clip.mediaID
    }

    // MARK: Reading

    /// The signals of a file covering what the options need: those kept, else (or for what they lack) read now
    /// in the background and kept. Waits for a drag to end before answering. nil, with `message` except when
    /// cancelled, when it couldn't.
    @MainActor
    func highlightSignals(of mediaID: UUID, options: HighlightOptions) async -> HighlightSignals? {
        guard let item = rootProject.mediaItem(mediaID), highlightsWork(on: mediaID) else {
            message = "Find highlights works on videos and sound files."
            return nil
        }
        let folder = analysisFolder
        let region = options.region?.clamped
        let progress = highlightProgress
        guard progress.begin(mediaID) else {
            message = "Highlights are already being found. Wait for it or cancel it first."
            return nil
        }
        defer { progress.end() }
        let cancellation = progress.flag
        return await withTaskCancellationHandler {
            await readHighlights(item, options: options, folder: folder, region: region)
        } onCancel: {
            cancellation.cancel()
        }
    }

    @MainActor
    private func readHighlights(_ original: MediaItem, options: HighlightOptions, folder: URL,
                                region: HighlightRegion?) async -> HighlightSignals? {
        let mediaID = original.id, progress = highlightProgress
        guard !progress.isCancelled else { return nil }
        await open()
        guard let item = rootProject.mediaItem(mediaID), Self.sameHighlightSource(original, item) else { return nil }
        guard !progress.isCancelled else { return nil }
        guard let entry = library.entry(mediaID),
              entry.asset.url.standardizedFileURL == library.url(item).standardizedFileURL else {
            message = "\(item.name) couldn't be opened."
            return nil
        }
        let streams = item.hasAudio ? entry.streams : []
        guard (!item.hasAudio || !streams.isEmpty), item.matchesAudioTrackIDs(streams.map { Int($0.trackID) }) else {
            message = "The recording’s audio tracks changed. Reopen the project."
            return nil
        }
        let route = HighlightRoute(item: item, count: streams.count, requested: options.voiceStream,
                                   confirmed: transcripts.confirmedMicrophones[mediaID] ?? [])
        if options.voiceStream != nil && route == nil {
            message = "Choose an available voice track."
            return nil
        }
        let voiceStream = route?.separate
        guard let source = HighlightLibrary.source(entry, action: route?.action ?? 0),
              await MediaFileIdentity.read(entry.asset.url) == entry.fileIdentity else {
            message = "The recording changed or could not be verified. Reopen the project."
            return nil
        }
        let cached = await HighlightLibrary.shared.load(mediaID, in: folder, source: source)
        guard !progress.isCancelled, !isGone else { return nil }
        let known = cached?.duration == item.duration ? cached : nil
        var signals = known ?? HighlightSignals(mediaID: mediaID, duration: item.duration)
        signals.duration = item.duration
        let sound = HighlightSoundPlan(route: route, cached: signals)
        let needsSound = sound.readAction || sound.readVoice
        let watches = item.kind == .video && (region != nil || options.readPicture)
        let needsPicture = watches && (signals.video == nil ||
            (region != nil && (signals.region != region || signals.video?.region.isEmpty != false)))
        // The shares of the bar: sound first, then the picture (decoding every frame takes longest).
        let soundShare = needsSound ? (needsPicture ? 0.3 : 1.0) : 0
        let flag = progress.flag
        let asset = entry.asset, length = entry.length

        let mainShare = sound.readAction ? (sound.readVoice ? soundShare * 0.6 : soundShare) : 0
        if sound.readAction {
            progress.setPhase(.sound)
            let main = streams[route?.action ?? 0]
            let report = progress.reporter(from: 0, to: mainShare)
            let audio = await Task.detached(priority: .utility) {
                HighlightAnalysis.sound(asset, track: main, length: length, tracksPitch: voiceStream == nil,
                                        cancel: flag, progress: report)
            }.value
            guard !flag.isCancelled else { return nil }
            guard let audio else {
                message = "The sound of \(item.name) couldn't be read."
                return nil
            }
            signals.audio = audio
        }
        if sound.readVoice, let voiceStream {
            progress.setPhase(.voice)
            let voiceTrack = streams[voiceStream]
            let report = progress.reporter(from: mainShare, to: soundShare)
            let voice = await Task.detached(priority: .utility) {
                HighlightAnalysis.sound(asset, track: voiceTrack, length: length, tracksPitch: true,
                                        cancel: flag, progress: report)
            }.value
            guard !flag.isCancelled else { return nil }
            guard let voice else {
                message = "Couldn’t read the chosen voice track."
                return nil
            }
            signals.voice = voice
            signals.voiceStream = voiceStream
        } else if voiceStream == nil {
            signals.voice = nil
            signals.voiceStream = nil
        }

        if needsPicture {
            progress.setPhase(.picture)
            let reader: FrameReader
            do {
                reader = try FrameReader.make(for: item, library: library, longSide: HighlightAnalysis.readingSize(region: region),
                                              context: EditorModel.analysisContext)
            } catch {
                message = (error as? LocalizedError)?.errorDescription ?? "Couldn't read the video."
                return nil
            }
            let report = progress.reporter(from: soundShare, to: 1)
            let duration = item.duration
            let job = Task.detached(priority: .utility) { () -> Result<HighlightVideoFeatures, Error> in
                Result { try HighlightAnalysis.picture(reader, duration: duration, region: region, progress: report) }
            }
            progress.attach { job.cancel() }
            let outcome = await withTaskCancellationHandler {
                await job.value
            } onCancel: { job.cancel() }
            guard !flag.isCancelled else { return nil }
            switch outcome {
            case .failure(let error):
                if !(error is CancellationError) {
                    message = (error as? LocalizedError)?.errorDescription ?? "Couldn't read the video: \(error.localizedDescription)"
                }
                return nil
            case .success(let video):
                signals.video = video
                signals.region = region
            }
        } else if signals.video == nil, item.kind == .video,
                  let scenes = SceneLibrary.shared.signal(for: mediaID, in: folder),
                  scenes.covers(TimeRange(start: .zero, duration: item.duration)) {
            // Read for scene detection already: its motion, for nothing.
            signals.video = HighlightVideoFeatures(scenes: scenes, seconds: signals.seconds)
        }

        guard !isGone, !flag.isCancelled, !Task.isCancelled,
              Self.sameHighlightSource(item, rootProject.mediaItem(mediaID)),
              library.entry(mediaID)?.asset === asset else { return nil }
        guard await MediaFileIdentity.read(asset.url) == entry.fileIdentity, !flag.isCancelled else { return nil }
        if signals != known {
            await HighlightLibrary.shared.keep(signals, in: folder, source: source)
        }
        while isDragging && !flag.isCancelled && !Task.isCancelled { try? await Task.sleep(nanoseconds: 100_000_000) }
        guard !isGone, !flag.isCancelled, !Task.isCancelled,
              Self.sameHighlightSource(item, rootProject.mediaItem(mediaID)),
              library.entry(mediaID)?.asset === asset else { return nil }
        return signals
    }
}
