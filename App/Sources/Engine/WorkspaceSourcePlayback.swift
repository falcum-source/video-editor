import AVFoundation
import Combine
import EditorCore
import UIKit

extension MediaLibrary.Loaded {
    // Use the loaded recording, including for projects imported before
    // portrait dimensions were stored upright in the Project bin.
    var sourcePixels: CGSize? {
        let t = preferredTransform
        guard video != nil,
              let size = ImportGeometry.upright(width: naturalSize.width, height: naturalSize.height,
                                                a: t.a, b: t.b, c: t.c, d: t.d) else { return nil }
        return CGSize(width: size.width, height: size.height)
    }
}

extension EditorModel {
    func sourcePixels(_ media: UUID, asset: ObjectIdentifier) -> CGSize? {
        guard let entry = library.entry(media), ObjectIdentifier(entry.asset) == asset else { return nil }
        return entry.sourcePixels
    }

    /// UI holds a weak identity, never a player item or an extra decoder.
    func sourceRecording(_ media: UUID) -> AnyObject? {
        guard let item = rootProject.mediaItem(media), let loaded = library.entry(media),
              loaded.canPlay(item), loaded.matchesCensorTracks(of: item),
              loaded.asset.url.standardizedFileURL == library.url(item).standardizedFileURL
        else { return nil }
        return loaded.asset
    }
}

/// An imported URL and its cached asset can survive a replacement in Files.
/// Keep one descriptor while the source is visible, including while paused.
/// A failed verification cannot be bypassed by switching away and back.
@MainActor final class WorkspaceSourceVerification: ObservableObject {
    enum State: Equatable { case checking, ready(ObjectIdentifier), changed }
    @Published private(set) var state = State.checking
    private var watcher: MediaFileIdentity.Watch?
    private var token = UUID()

    func clear() {
        token = UUID()
        watcher = nil
        state = .checking
    }

    func verify(media: UUID, asset: ObjectIdentifier, library: MediaLibrary) async {
        clear()
        guard let loaded = library.entry(media), ObjectIdentifier(loaded.asset) == asset,
              let identity = loaded.fileIdentity else { state = .changed; return }
        let request = token
        let watch = await identity.watch(loaded.asset.url) { [weak self] in
            guard let self, self.token == request else { return }
            self.clear()
            self.state = .changed
        }
        guard !Task.isCancelled, token == request else { return }
        guard let watch, await MediaFileIdentity.read(loaded.asset.url) == identity,
              library.entry(media)?.asset === loaded.asset else {
            if token == request { state = .changed }
            return
        }
        guard !Task.isCancelled, token == request else { return }
        watcher = watch
        state = .ready(asset)
    }
}

final class WorkspaceSourceClock: ObservableObject {
    @Published var frame: Int64 = 0
}

/// Installed only for an explicit Source play. Program, recording and speech
/// review always reclaim transport, even while AVFoundation is preparing.
final class WorkspaceSourcePlayback: ObservableObject {
    typealias Failure = WorkspaceSourcePlan.Failure
    enum State: Equatable { case idle, preparing, playing, failed(String) }
    @Published private(set) var state = State.idle
    private(set) var silentRange = false
    var active: Bool { state == .preparing || state == .playing }
    @MainActor var preview: PreviewSurface? { player.map { PreviewSurface(player: $0) } }
    let clock = WorkspaceSourceClock()
    private var player: AVPlayer?
    private var timeObserver: Any?
    private var status: NSKeyValueObservation?
    private var preparation: Task<Void, Never>?
    private var observers = Set<AnyCancellable>()
    private var fileWatch: MediaFileIdentity.Watch?
    private var generation = UUID()
    private var plan: WorkspaceSourcePlan?
    private var land: ((Int64) -> Void)?

    deinit {
        preparation?.cancel()
        status?.invalidate()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        player?.pause()
    }

    func stop() { finish(.idle) }

    private func finish(_ result: State, ended: Bool = false) {
        generation = UUID()
        preparation?.cancel()
        preparation = nil
        observers.removeAll()
        status?.invalidate()
        status = nil
        fileWatch = nil
        player?.pause()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let player, let plan {
            let at = player.currentTime()
            if ended || at.isNumeric { land?(plan.frame(elapsed: ended ? plan.range.duration : Time(at))) }
        }
        land = nil
        plan = nil
        player?.replaceCurrentItem(with: nil)
        player = nil
        silentRange = false
        if state != result { state = result }
    }

    @MainActor
    func start(model: EditorModel, media: UUID, marks: TimeRange, cursor: Int64, stream: Int?,
               onStop: @escaping (Int64) -> Void) {
        stop()
        let token = generation
        do {
            guard eligible(model), let source = model.rootProject.mediaItem(media),
                  let entry = model.library.entry(media), model.sourceRecording(media) === entry.asset,
                  let identity = entry.fileIdentity else { throw Failure.changed }
            let request = try WorkspaceSourcePlan(media: source, rate: model.rootProject.settings.frameRate,
                                                   marks: marks, cursor: cursor, stream: stream,
                                                   trackIDs: entry.streams.map { Int($0.trackID) },
                                                   censored: stream != nil && model.rootProject.censoredMediaIDs.contains(media))
            if model.sourcePlayback !== self { model.sourcePlayback?.stop() }
            model.sourcePlayback = self
            model.speakerAudition.stop()
            model.player.pause()
            state = .preparing
            clock.frame = request.frame(elapsed: .zero)
            land = onStop
            plan = request
            watch(model, token: token)
            preparation = Task { @MainActor [weak self, weak model] in
                do {
                    let watch = await identity.watch(entry.asset.url) { [weak self] in
                        guard let self, self.generation == token else { return }
                        self.finish(.failed(Failure.changed.localizedDescription))
                    }
                    guard let watch else { throw Failure.changed }
                    try Task.checkCancellation()
                    let cut = try await Self.composition(request, from: entry, video: source.kind == .video)
                    try Task.checkCancellation()
                    guard let self, self.generation == token else { return }
                    guard let model, self.eligible(model), !model.player.isPlaying, !model.speakerAudition.active,
                          model.rootProject.mediaItem(media) == source, model.sourceRecording(media) === entry.asset
                    else { throw Failure.changed }
                    self.fileWatch = watch
                    self.silentRange = cut.silentRange
                    self.play(cut.asset, request: request, token: token)
                } catch {
                    guard let self, self.generation == token else { return }
                    self.finish(.failed((error as? Failure ?? .unavailable).localizedDescription))
                }
            }
        } catch { finish(.failed(error.localizedDescription)) }
    }

    @MainActor private func eligible(_ model: EditorModel) -> Bool {
        model.isOpen && !model.isGone && !model.isDragging && !model.isImporting &&
        !model.isRecordingVoiceOver && !model.voiceOver.isRecording && !model.exporter.isExporting &&
        UIApplication.shared.applicationState == .active
    }

    private func watch(_ model: EditorModel, token: UUID) {
        let cancel: () -> Void = { [weak self] in
            guard let self, self.generation == token else { return }
            self.stop()
        }
        model.player.$isPlaying.filter { $0 }.sink { _ in cancel() }.store(in: &observers)
        model.player.$time.dropFirst().sink { _ in cancel() }.store(in: &observers)
        model.$history.dropFirst().sink { _ in cancel() }.store(in: &observers)
        model.$timelinePath.dropFirst().sink { _ in cancel() }.store(in: &observers)
        model.$isRecordingVoiceOver.filter { $0 }.sink { _ in cancel() }.store(in: &observers)
        model.$isImporting.filter { $0 }.sink { _ in cancel() }.store(in: &observers)
        model.exporter.$isExporting.filter { $0 }.sink { _ in cancel() }.store(in: &observers)
        model.speakerAudition.$state.dropFirst().sink { _ in cancel() }.store(in: &observers)
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification,
                     AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification,
                     AVAudioSession.mediaServicesWereResetNotification] {
            NotificationCenter.default.publisher(for: name).receive(on: DispatchQueue.main)
                .sink { _ in cancel() }.store(in: &observers)
        }
    }

    private func play(_ cut: AVComposition, request: WorkspaceSourcePlan, token: UUID) {
        preparation = nil
        let item = AVPlayerItem(asset: cut)
        item.forwardPlaybackEndTime = min(cut.duration, request.range.duration.cm)
        let transport = AVPlayer(playerItem: item)
        transport.actionAtItemEnd = .pause
        transport.allowsExternalPlayback = false
        player = transport
        let done: (Bool) -> Void = { [weak self] success in
            guard let self, self.generation == token else { return }
            self.finish(success ? .idle : .failed(Failure.unavailable.localizedDescription), ended: success)
        }
        let center = NotificationCenter.default
        center.publisher(for: .AVPlayerItemDidPlayToEndTime, object: item)
            .receive(on: DispatchQueue.main).sink { _ in done(true) }.store(in: &observers)
        center.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item)
            .receive(on: DispatchQueue.main).sink { _ in done(false) }.store(in: &observers)
        status = item.observe(\.status, options: [.initial, .new]) { item, _ in
            if item.status == .failed { DispatchQueue.main.async { done(false) } }
        }
        // Only the scrub display observes these ticks. The native player
        // layer presents at the source rate without rebuilding the panels.
        timeObserver = transport.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 12),
                                                          queue: .main) { [weak self] at in
            MainActor.assumeIsolated {
                guard let self, self.generation == token, at.isNumeric else { return }
                self.clock.frame = request.frame(elapsed: Time(at))
            }
        }
        state = .playing
        transport.play()
    }

    struct Cut {
        let asset: AVComposition
        let silentRange: Bool
    }

    /// Never attach the raw recording. The player can only select the
    /// requested track, with no material before In or beyond Out.
    static func composition(_ plan: WorkspaceSourcePlan, from entry: MediaLibrary.Loaded,
                            video: Bool) async throws -> Cut {
        guard let identity = entry.fileIdentity, await MediaFileIdentity.read(entry.asset.url) == identity
        else { throw Failure.changed }
        let cut = AVMutableComposition()
        var tracks: [AVAssetTrack] = []
        var silentRange = false
        if video {
            guard let picture = entry.video, picture.asset === entry.asset else { throw Failure.changed }
            tracks.append(picture)
        }
        if let index = plan.stream {
            guard let audio = entry.audio(stream: index), Int(audio.trackID) == plan.trackID,
                  audio.asset === entry.asset else { throw Failure.changed }
            tracks.append(audio)
        }
        for source in tracks {
            try Task.checkCancellation()
            let (own, scale) = try await source.load(.timeRange, .naturalTimeScale)
            try Task.checkCancellation()
            guard scale > 0, own.start.isNumeric, own.duration.isNumeric else { throw Failure.unavailable }
            let sound = source.mediaType == .audio
            let base = plan.range.start.cm
            var start = max(own.start, base)
            var end = min(own.end, plan.range.end.cm)
            if sound {
                start = start.convertScale(scale, method: .roundTowardPositiveInfinity)
                end = end.convertScale(scale, method: .roundTowardNegativeInfinity)
            }
            // A late microphone (or one that stopped early) must not
            // suppress a valid picture or substitute an unselected track.
            guard end > start else {
                if sound && video { silentRange = true; continue }
                throw sound ? Failure.audio : Failure.unavailable
            }
            guard let track = cut.addMutableTrack(withMediaType: source.mediaType,
                                                  preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw Failure.unavailable }
            // Keep the capture clock even for an irregular video cadence.
            if sound {
                track.naturalTimeScale = scale
            } else {
                track.naturalTimeScale = PictureClock.combining(scale, with: plan.rate.frameCM.timescale)
                track.preferredTransform = entry.preferredTransform
            }
            let offset = sound ? CMTimeSubtract(start, base).convertScale(scale, method: .roundTowardZero)
                               : CMTimeSubtract(start, base)
            try track.insertTimeRange(CMTimeRange(start: start, end: end), of: source, at: offset)
            let pieces = track.segments.filter { !$0.isEmpty }
            if sound && video && pieces.isEmpty {
                cut.removeTrack(track)
                silentRange = true
                continue
            }
            guard !pieces.isEmpty, pieces.allSatisfy({ $0.sourceTrackID == source.trackID }) else { throw Failure.changed }
            if sound && !pieces.allSatisfy({ $0.timeMapping.source.start >= start && $0.timeMapping.source.end <= end }) {
                throw Failure.changed
            }
        }
        guard cut.duration.isNumeric, cut.duration > .zero else { throw Failure.unavailable }
        guard await MediaFileIdentity.read(entry.asset.url) == identity else { throw Failure.changed }
        return Cut(asset: cut, silentRange: silentRange)
    }
}
