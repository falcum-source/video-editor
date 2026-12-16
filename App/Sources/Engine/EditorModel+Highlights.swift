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
        case sound, voice, picture

        var title: String {
            switch self {
            case .sound: return "Listening for action"
            case .voice: return "Listening to your voice"
            case .picture: return "Watching the picture"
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

extension EditorModel {
    // MARK: Finding

    /// Reads a recording (the first time, or what the options add: another voice stream, a region) and picks its
    /// highlights, in time order, in the file's own time; only inside `within` when given. nil, with `message`
    /// (none when cancelled), when it couldn't be read; empty, with `message`, when nothing stood out.
    @MainActor
    func findHighlights(inMedia mediaID: UUID, options: HighlightOptions = HighlightOptions(),
                        within: TimeRange? = nil) async -> [Highlight]? {
        guard await highlightSignals(of: mediaID, options: options) != nil else { return nil }
        guard let found = highlights(inMedia: mediaID, options: options, within: within) else { return nil }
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
        return await findHighlights(inMedia: clip.mediaID, options: options, within: clip.sourceRange)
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
        guard let signals = HighlightLibrary.shared.signals(for: mediaID, in: analysisFolder) else { return nil }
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
        guard let current else { return false }
        return current.id == item.id && current.fileName == item.fileName && current.kind == item.kind
            && current.duration == item.duration && current.hasAudio == item.hasAudio
    }

    private func highlightsWork(on mediaID: UUID) -> Bool {
        guard let item = rootProject.mediaItem(mediaID) else { return false }
        return (item.kind == .video || item.kind == .audio) && item.duration > .zero
    }

    // MARK: Using them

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
        guard let found = await findHighlights(inMedia: mediaID, options: options), !found.isEmpty else { return false }
        return makeHighlightSubclips(found, mediaID: mediaID) != nil
    }

    /// Finds the highlights of a recording and assembles them in a new sequence ("Assemble Highlights").
    @MainActor
    @discardableResult
    func assembleHighlights(ofMedia mediaID: UUID, options: HighlightOptions = HighlightOptions(),
                            crossfade: Time = Time(seconds: 0.5)) async -> UUID? {
        guard let found = await findHighlights(inMedia: mediaID, options: options), !found.isEmpty else { return nil }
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
        let known = HighlightLibrary.shared.signals(for: mediaID, in: folder)
        let region = options.region?.clamped
        let progress = highlightProgress
        guard progress.begin(mediaID) else {
            message = "Highlights are already being found. Wait for it or cancel it first."
            return nil
        }
        defer { progress.end() }
        await open()
        guard !progress.isCancelled else { return nil }
        guard let entry = library.entry(mediaID),
              entry.asset.url.standardizedFileURL == library.url(item).standardizedFileURL else {
            message = "\(item.name) couldn't be opened."
            return nil
        }
        let streams: [AVAssetTrack]
        do {
            streams = item.hasAudio ? try await entry.asset.loadTracks(withMediaType: .audio) : []
        } catch {
            message = "Couldn’t load the recording’s audio tracks."
            return nil
        }
        if let requested = options.voiceStream, !streams.indices.contains(requested) {
            message = "Choose an available voice track."
            return nil
        }
        var voiceStream: Int? = nil
        if streams.count > 1 {
            let wanted = options.voiceStream ?? streams.count - 1
            voiceStream = wanted > 0 && wanted < streams.count ? wanted : nil
        }
        var signals = known ?? HighlightSignals(mediaID: mediaID, duration: item.duration)
        signals.duration = item.duration
        let needsSound = !streams.isEmpty && (signals.audio == nil || signals.voiceStream != voiceStream
                                                || (voiceStream != nil && signals.voice == nil))
        let watches = item.kind == .video && (region != nil || options.readPicture)
        let needsPicture = watches && (signals.video == nil || signals.region != region
                                       || (region != nil && signals.video?.region.isEmpty != false))
        // The shares of the bar: sound first, then the picture (decoding every frame takes longest).
        let soundShare = needsSound ? (needsPicture ? 0.3 : 1.0) : 0
        let flag = progress.flag
        let asset = entry.asset, length = entry.length

        if needsSound {
            progress.setPhase(.sound)
            let main = streams[0], voiceTrack = voiceStream.map { streams[$0] }
            let mainShare = voiceTrack == nil ? soundShare : soundShare * 0.6
            let reportMain = progress.reporter(from: 0, to: mainShare)
            let audio = await Task.detached(priority: .utility) {
                HighlightAnalysis.sound(asset, track: main, length: length, tracksPitch: voiceTrack == nil,
                                        cancel: flag, progress: reportMain)
            }.value
            guard !flag.isCancelled else { return nil }
            guard let audio else {
                message = "The sound of \(item.name) couldn't be read."
                return nil
            }
            var voice: HighlightAudioFeatures? = nil
            if let voiceTrack {
                progress.setPhase(.voice)
                let reportVoice = progress.reporter(from: mainShare, to: soundShare)
                voice = await Task.detached(priority: .utility) {
                    HighlightAnalysis.sound(asset, track: voiceTrack, length: length, tracksPitch: true,
                                            cancel: flag, progress: reportVoice)
                }.value
                guard !flag.isCancelled else { return nil }
                guard voice != nil else {
                    message = "Couldn’t read the chosen voice track."
                    return nil
                }
            }
            signals.audio = audio
            signals.voice = voice
            signals.voiceStream = voice == nil ? nil : voiceStream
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
            let outcome = await job.value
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
        if signals != known {
            do { try HighlightLibrary.shared.save(signals, in: folder) } catch {
                // Still usable now; it is read again next time.
            }
        }
        while isDragging && !flag.isCancelled && !Task.isCancelled { try? await Task.sleep(nanoseconds: 100_000_000) }
        guard !isGone, !flag.isCancelled, !Task.isCancelled,
              Self.sameHighlightSource(item, rootProject.mediaItem(mediaID)),
              library.entry(mediaID)?.asset === asset else { return nil }
        return signals
    }
}
