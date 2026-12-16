import AVFoundation
import Combine
import EditorCore
import UIKit

/// Main-thread transport for a single review. It never configures the audio
/// session, replaces the editor's player item, or writes project history.
final class SpeakerAudition: ObservableObject {
    enum State: Equatable {
        case idle, preparing, playing, finished, failed(String)
    }

    @Published private(set) var state: State = .idle
    private(set) var solo: MediaAudioStream?
    var active: Bool { state == .preparing || state == .playing }

    private var fileWatch: MediaFileIdentity.Watch?
    private var transport: AVPlayer?
    private var preparation: Task<Void, Never>?
    private var status: NSKeyValueObservation?
    private var watching = Set<AnyCancellable>()
    private var generation = UUID()

    func stop() { finish(.idle) }

    private func finish(_ result: State) {
        generation = UUID()
        preparation?.cancel()
        preparation = nil
        fileWatch = nil
        watching.removeAll()
        status?.invalidate()
        status = nil
        transport?.pause()
        transport = nil
        solo = nil
        if state != result { state = result }
    }

    /// On an explicit pin or switch, check the same edit, route and censor
    /// rules as playback. No media reads here. Revalidate when Play is tapped.
    @MainActor
    func checkExample(model: EditorModel, source: UUID?, timeline: [TimelineWord], selection: ClosedRange<Int>) throws {
        _ = try resolve(model: model, source: source, timeline: timeline, selection: selection)
    }

    @MainActor
    private func resolve(model: EditorModel, source: UUID?, timeline: [TimelineWord], selection: ClosedRange<Int>,
                         solo: SpeakerPassage.Solo? = nil)
        throws -> (SpeakerPassage, Transcript, MediaItem, MediaLibrary.Loaded, [Int]?) {
        let id: UUID
        if let source { id = source }
        else if timeline.indices.contains(selection.lowerBound) { id = timeline[selection.lowerBound].mediaID }
        else { throw SpeakerPassage.Failure.selection }
        guard let file = model.transcripts.transcript(id), let item = model.rootProject.mediaItem(id),
              let entry = model.library.entry(id) else { throw SpeakerPassage.Failure.unavailable }
        let saved = model.transcripts.sourceStreams(id)
        let passage = try SpeakerPassage(root: model.rootProject, project: model.project, transcript: file,
                                          source: source, timeline: timeline, selection: selection,
                                          saved: saved, trackIDs: entry.streams.map { Int($0.trackID) }, solo: solo)
        // Validate every saved track even when rendering just the chosen one.
        guard entry.fileIdentity != nil,
              model.library.reviewedAudio(item, streams: saved ?? passage.streams)?.asset === entry.asset
        else { throw SpeakerPassage.Failure.changed }
        return (passage, file, item, entry, saved)
    }

    @MainActor
    func start(model: EditorModel, source: UUID?, timeline: [TimelineWord], selection: ClosedRange<Int>,
               solo: SpeakerPassage.Solo? = nil) {
        stop()
        let token = generation
        do {
            guard model.isOpen, !model.isGone, !model.isRecordingVoiceOver, !model.voiceOver.isRecording,
                  UIApplication.shared.applicationState == .active else { throw SpeakerPassage.Failure.unavailable }
            let (passage, file, item, entry, saved) = try resolve(model: model, source: source, timeline: timeline,
                                                                  selection: selection, solo: solo)
            let id = passage.mediaID
            model.player.pause()
            self.solo = solo?.stream
            state = .preparing
            watch(model, token: token)
            preparation = Task { @MainActor [weak self, weak model] in
                do {
                    guard let identity = entry.fileIdentity else { throw SpeakerPassage.Failure.changed }
                    let watch = await identity.watch(entry.asset.url) { [weak self] in
                        guard let self, self.generation == token else { return }
                        self.finish(.failed(SpeakerPassage.Failure.changed.localizedDescription))
                    }
                    guard let watch else { throw SpeakerPassage.Failure.changed }
                    try Task.checkCancellation()
                    let audio = try await Self.audio(passage, from: entry)
                    guard let model, !Task.isCancelled else { throw SpeakerPassage.Failure.changed }
                    try await model.transcripts.checkForAudition(id)
                    guard let self, self.generation == token, !Task.isCancelled else { return }
                    self.fileWatch = watch
                    guard !model.isGone, model.isOpen, !model.isRecordingVoiceOver,
                          !model.player.isPlaying, UIApplication.shared.applicationState == .active,
                          model.rootProject.mediaItem(id) == item, model.transcripts.transcript(id) == file,
                          model.transcripts.sourceStreams(id) == saved,
                          model.library.reviewedAudio(item, streams: saved ?? passage.streams)?.asset === entry.asset
                    else { throw SpeakerPassage.Failure.changed }
                    self.play(audio, duration: passage.range.duration, token: token)
                } catch {
                    guard let self, self.generation == token else { return }
                    self.finish(.failed(error.localizedDescription))
                }
            }
        } catch {
            finish(.failed(error.localizedDescription))
        }
    }

    private func watch(_ model: EditorModel, token: UUID) {
        let cancel: () -> Void = { [weak self] in
            guard let self, self.generation == token else { return }
            self.stop()
        }
        // The editor publishes these synchronously on main, before another
        // player can start, a source can change or an undo can install a new edit.
        model.player.$isPlaying.filter { $0 }.sink { _ in cancel() }.store(in: &watching)
        model.$isRecordingVoiceOver.filter { $0 }.sink { _ in cancel() }.store(in: &watching)
        model.speakerPlaybackChanges.sink { _ in cancel() }.store(in: &watching)
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification,
                     AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification,
                     AVAudioSession.mediaServicesWereResetNotification] {
            NotificationCenter.default.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { _ in cancel() }.store(in: &watching)
        }
    }

    private func play(_ audio: AVComposition, duration: Time, token: UUID) {
        preparation = nil
        let item = AVPlayerItem(asset: audio)
        item.forwardPlaybackEndTime = min(audio.duration, duration.cm)
        let player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause
        transport = player
        let finish: (Bool) -> Void = { [weak self] played in
            guard let self, self.generation == token else { return }
            self.finish(played ? .finished : .failed(SpeakerPassage.Failure.unavailable.localizedDescription))
        }
        let center = NotificationCenter.default
        center.publisher(for: .AVPlayerItemDidPlayToEndTime, object: item)
            .receive(on: DispatchQueue.main).sink { _ in finish(true) }.store(in: &watching)
        center.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item)
            .receive(on: DispatchQueue.main).sink { _ in finish(false) }.store(in: &watching)
        status = item.observe(\.status, options: [.initial, .new]) { item, _ in
            if item.status == .failed { DispatchQueue.main.async { finish(false) } }
        }
        state = .playing
        player.play()
    }

    /// No preroll or timer-based stop. Only selected audio exists in this
    /// composition. Round inward on each track's grid and preserve late starts.
    static func audio(_ passage: SpeakerPassage, from entry: MediaLibrary.Loaded) async throws -> AVComposition {
        guard let identity = entry.fileIdentity, await MediaFileIdentity.read(entry.asset.url) == identity else {
            throw SpeakerPassage.Failure.changed
        }
        let mix = AVMutableComposition()
        for index in passage.streams {
            try Task.checkCancellation()
            guard let source = entry.audio(stream: index) else { throw SpeakerPassage.Failure.changed }
            let (own, scale) = try await source.load(.timeRange, .naturalTimeScale)
            try Task.checkCancellation()
            guard scale > 0, own.start.isNumeric, own.duration.isNumeric else { throw SpeakerPassage.Failure.unavailable }
            let start = max(own.start, passage.range.start.cm).convertScale(scale, method: .roundTowardPositiveInfinity)
            let end = min(own.end, passage.range.end.cm).convertScale(scale, method: .roundTowardNegativeInfinity)
            guard end > start else { continue }
            guard let track = mix.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw SpeakerPassage.Failure.unavailable }
            track.naturalTimeScale = scale
            let offset = CMTimeSubtract(start, passage.range.start.cm).convertScale(scale, method: .roundTowardZero)
            try track.insertTimeRange(CMTimeRange(start: start, end: end), of: source, at: offset)
            guard track.segments.filter({ !$0.isEmpty }).allSatisfy({
                $0.sourceTrackID == source.trackID && $0.timeMapping.source.start >= start && $0.timeMapping.source.end <= end
            }) else { throw SpeakerPassage.Failure.changed }
        }
        guard mix.duration.isNumeric, mix.duration > .zero else { throw SpeakerPassage.Failure.unavailable }
        guard await MediaFileIdentity.read(entry.asset.url) == identity else { throw SpeakerPassage.Failure.changed }
        return mix
    }
}

extension EditorModel {
    struct SpeakerPlaybackTracks: Equatable {
        let choices: [SpeakerPassage.Solo]
        fileprivate let loadID: UUID
    }

    @MainActor
    func speakerPlaybackTracks(for id: UUID) -> SpeakerPlaybackTracks? {
        guard let route = transcripts.sourceStreams(id), route.count > 1,
              let item = rootProject.mediaItem(id), let entry = library.entry(id),
              entry.fileIdentity != nil else { return nil }
        let choices = SpeakerPassage.Solo.choices(item: item, saved: route)
        guard !choices.isEmpty else { return nil }
        return SpeakerPlaybackTracks(choices: choices, loadID: entry.loadID)
    }

    /// Invalidate an open chooser on the same edits that interrupt playback.
    var speakerPlaybackChanges: AnyPublisher<Void, Never> {
        Publishers.Merge3($history.dropFirst().map { _ in () },
                          $timelinePath.dropFirst().map { _ in () },
                          transcripts.$all.dropFirst().map { _ in () }).eraseToAnyPublisher()
    }
}
