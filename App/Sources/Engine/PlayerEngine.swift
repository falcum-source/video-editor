import AVFoundation
import Combine
import CoreGraphics
import EditorCore
import ImageIO
import QuartzCore

/// A value with a publisher of its own (`$name`) that does NOT announce the object holding it as changed: for
/// values that change many times a second, so views that observe the whole object aren't redrawn as often.
@propertyWrapper
struct Unannounced<Value> {
    private let subject: CurrentValueSubject<Value, Never>

    init(wrappedValue: Value) { subject = CurrentValueSubject(wrappedValue) }

    var wrappedValue: Value {
        get { subject.value }
        nonmutating set { subject.send(newValue) }
    }

    /// Every change, at once (on the thread that made it: the main thread here).
    var projectedValue: AnyPublisher<Value, Never> { subject.eraseToAnyPublisher() }
}

/// The playhead alone, as an object of its own: it changes about 60 times a second while playing. A view that
/// moves with the playhead at the display's rate (a playhead line, a timecode) observes this, not the player.
final class PlayheadClock: ObservableObject {
    @Published fileprivate(set) var time: Time = .zero
}

/// Plays the timeline. Used from the main thread.
///
/// Observing it redraws a view when playing starts or stops, the duration changes, and with the playhead: on every
/// change while paused (a seek, a scrub) but at most `announcedTimesPerSecond` times a second while playing, so a
/// panel that only needs to know roughly where the playhead is (keyframe buttons, overlays) isn't redrawn 60 times
/// a second. Display-rate playhead: `clock` (or `$time`, which sends every change).
final class PlayerEngine: ObservableObject {
    let player: AVPlayer
    /// Reattach before a live grade edit seeks the replacement composition.
    var scopeDrawingChanged: (() -> Void)?
    /// The playhead. While playing it follows the player (about 60 times a second, so the timeline scrolling
    /// under it is as smooth as a 60 fps picture); a seek sets it at once. `$time` sends every change; the
    /// player itself announces it less often while playing (see above).
    @Unannounced private(set) var time: Time = .zero
    /// The playhead at the display's rate, for views that move with it.
    let clock = PlayheadClock()
    /// How often a second observers of the player hear of the playhead while playing.
    static let announcedTimesPerSecond: Double = 15
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var duration: Time = .zero
    /// How smoothly it played over about the last second; refreshed once a second while playing. Not announced
    /// (`$stats` sends it; `model.performance` republishes it for an overlay).
    @Unannounced private(set) var stats = PlaybackStats()
    /// How large the preview draws its frames. Only the player's copy of the timeline is drawn smaller; export
    /// uses the builder's, at the project's size. Changing it redraws the frame on screen.
    var previewQuality: PreviewQuality {
        didSet { if previewQuality != oldValue { applyPreviewSize(force: true) } }
    }
    /// With `.auto`: how much smaller than the view's size the preview draws, from the adaptive quality
    /// (PerformanceMonitor.swift); 1 as usual.
    var adaptiveScale: CGFloat = 1 {
        didSet {
            guard adaptiveScale != oldValue, previewQuality == .auto else { return }
            // Smaller at once, also while playing (it is struggling); larger only once playing stops, as a new
            // drawing makes the picture start again from the frames already decoded.
            applyPreviewSize(force: true, whilePlaying: adaptiveScale < oldValue)
        }
    }

    /// One frame of the loaded timeline.
    private(set) var frame: Time = FrameRate.fps30.frame
    /// The J/K/L shuttle's speed while playing: 1 for normal play, 2, 4, 8 faster, negative backward (`shuttle`).
    @Published private(set) var shuttleRate: Double = 1 {
        didSet { meter.setRate(shuttleRate) }
    }
    /// Steps the playhead back frame by frame while shuttling backward on a timeline the player can't play
    /// backward itself; nil otherwise.
    private var reverseStepper: Timer?
    /// The part of a frame the stepper owes from its last tick.
    private var reverseCarry: Double = 0
    private var timeObserver: Any?
    /// While playing: moves the playhead once per frame of the screen (up to 120 Hz on ProMotion), in step with
    /// the display, so the timeline scrolling under it doesn't judder. The 60 Hz time observer is the fallback.
    private var displayLink: CADisplayLink?
    private var lastDisplayTick: CFTimeInterval?
    private var endObserver: NSObjectProtocol?
    private var sessionObservers: [NSObjectProtocol] = []
    private var statusObservation: NSKeyValueObservation?
    /// How the loaded timeline's files are laid out in time (`layout(of:)`), so `update` can tell whether a new
    /// timeline only draws or mixes differently.
    private var loadedLayout = Layout()
    private weak var loadedItem: AVPlayerItem?
    /// The loaded timeline's drawing as built, at the project's size; the player gets a copy at the preview size.
    private var fullComposition: AVVideoComposition?

    /// The SDR working space is a sequence-wide choice, including for an
    /// Automatic clip. Read the installed drawing without scanning the edit.
    var usesManualToneMapping: Bool {
        guard let kind = fullComposition?.customVideoCompositorClass else { return false }
        return ObjectIdentifier(kind) == ObjectIdentifier(ToneMappingCompositor.self)
    }

    /// The preview picture's size on the screen in pixels (`setViewPixelSize`), for `PreviewQuality.auto`.
    private var viewPixelSize: CGSize?
    private var pendingViewSize: DispatchWorkItem?
    /// A new preview size waits for playing to stop: swapping the drawing while playing makes the picture jump.
    private var previewSizeWaits = false
    private let meter = PlaybackMeter()
    var measurementStartedAt: TimeInterval? { meter.startedAt }
    private var announcements = PlayheadAnnouncements(interval: 1 / PlayerEngine.announcedTimesPerSecond)

    private var seeks = PreviewSeekQueue()
    /// How far a scrub's in-between seek may land from its target, either way: room to show a frame the decoder
    /// can reach quickly (near a key frame) instead of decoding up to the exact one.
    static let scrubTolerance = CMTime(value: 1, timescale: 4)
    /// Changing timelines or replaying invalidates completions already on the main queue.
    private var seekGeneration = 0
    /// Playing from the end starts only once the jump back to the start has landed, or the player would stop at
    /// the end again straight away.
    private var playWhenSeekLands = false

    init(previewQuality: PreviewQuality = .saved) {
        self.previewQuality = previewQuality
        player = AVPlayer()
        player.actionAtItemEnd = .pause
        // Let AVPlayer preserve playback intent through starvation. With automatic waiting disabled
        // an empty buffer can become a pause, requiring another tap to continue.
        player.automaticallyWaitsToMinimizeStalling = true
        // Sound plays with the silent switch on, as in any video app. Not being able to set it is no reason to stop.
        let session = AVAudioSession.sharedInstance()
        VoiceOverSession.shared.whenIdle {
            try? session.setCategory(.playback, mode: .default, options: [])
        }
        // AVPlayer can already be paused while a replay or a timeline replacement is
        // seeking. There may be no rate change to cancel the deferred Play in that case.
        let center = NotificationCenter.default
        sessionObservers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session,
                                                    queue: .main) { [weak self] note in
            let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                self?.pauseForAudioLoss()
            }
        })
        sessionObservers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session,
                                                    queue: .main) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if type == AVAudioSession.InterruptionType.began.rawValue { self?.pauseForAudioLoss() }
        })

        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 60),
                                                      queue: DispatchQueue.main) { [weak self] _ in
            guard let self, self.isPlaying,
                  Self.needsPeriodicTick(lastDisplay: self.lastDisplayTick, now: CACurrentMediaTime()) else { return }
            // A callback queued before a seek can arrive after it completes. Read the current item now.
            self.follow()
        }

        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil,
                                                             queue: OperationQueue.main) { [weak self] note in
            guard let self = self, let item = note.object as? AVPlayerItem, item === self.player.currentItem else {
                return
            }
            self.finishPause(onlyAtBoundary: true)
        }

        // The player stopping by itself (a phone call, another app taking the sound).
        statusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.meter.setWaiting(self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
                                      at: ProcessInfo.processInfo.systemUptime)
                self.reconcilePause()
            }
        }
    }

    deinit {
        displayLink?.invalidate()
        if let timeObserver = timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver = endObserver { NotificationCenter.default.removeObserver(endObserver) }
        for observer in sessionObservers { NotificationCenter.default.removeObserver(observer) }
        statusObservation?.invalidate()
    }

    /// Shows a newly built timeline and keeps the playhead where it was (at the new end if the timeline got
    /// shorter). nil: nothing to play. Keeps playing if it was playing.
    /// Only an ordinary project edit allows reuse. Explicit media refreshes must reopen even the same URL.
    func load(_ built: BuiltTimeline?, allowingReuse: Bool = false) {
        let layout = built.map { Self.layout(of: $0) } ?? Layout()
        if allowingReuse, let built, update(built, layout: layout) { return }

        let wasPlaying = isPlaying
        player.pause()
        // Keep the latest decoded position, even if the synchronous build
        // held up display ticks. Read before dropping any pending target.
        let stopped = built == nil ? nil : stoppedPosition()
        discardSeeks()

        guard let built = built else {
            loadedLayout = Layout()
            loadedItem = nil
            fullComposition = nil
            player.replaceCurrentItem(with: nil)
            scopeDrawingChanged?()
            drawingSize = nil
            setPlaying(false)
            duration = .zero
            setTime(.zero)
            return
        }

        // A copy: the builder's composition must not change under a player that is showing it.
        let item = AVPlayerItem(asset: built.composition.copy() as? AVAsset ?? built.composition)
        fullComposition = built.videoComposition
        item.videoComposition = previewComposition(built.videoComposition)
        item.audioMix = built.audioMix
        item.audioTimePitchAlgorithm = .spectral
        // A short read-ahead for local edits limits discarded work when the user jumps or replays.
        item.preferredForwardBufferDuration = 0.5

        let oneFrame = Time(built.videoComposition.frameDuration)
        frame = oneFrame > .zero ? oneFrame : FrameRate.fps30.frame
        duration = built.duration
        loadedLayout = layout
        loadedItem = item
        player.replaceCurrentItem(with: item)
        scopeDrawingChanged?()
        drawingSize = item.videoComposition?.renderSize
        meter.stop()

        let kept = (stopped?.position ?? time).clamped(.zero, duration)
        if wasPlaying && (kept >= duration || stopped?.terminal == true) { setPlaying(false) }
        playWhenSeekLands = isPlaying && reverseStepper == nil
        seek(to: kept)
    }

    /// Shows a rebuilt timeline that plays the same pieces of the same files at the same times as the loaded one
    /// (only how frames are drawn or the sound is mixed changed: a clip's scale, colour, volume… while a slider
    /// is dragged). Only the drawing and the mix are swapped, so the player keeps its item, its time and its
    /// playing, and doesn't flash or stall as with `load`. Paused, the frame on screen is drawn again. False, and
    /// nothing changes, when the timeline is laid out differently: `load` it instead.
    @discardableResult
    func update(_ built: BuiltTimeline) -> Bool {
        update(built, layout: Self.layout(of: built))
    }

    private var usableItem: AVPlayerItem? {
        guard let item = player.currentItem, item === loadedItem, item.status != .failed else { return nil }
        return item
    }

    var hasUsableTimeline: Bool { usableItem != nil }

    private func update(_ built: BuiltTimeline, layout: Layout) -> Bool {
        guard let item = usableItem,
              built.duration == duration, !loadedLayout.values.isEmpty, layout == loadedLayout else { return false }
        // An inspector edit can refresh the drawing during a deferred size change.
        let keepSize = isPlaying && previewSizeWaits && built.videoComposition.renderSize == fullComposition?.renderSize
        // Moving a microphone fader rebuilds the audio mix up to 30 times
        // a second. Preserve the decoder, scopes, meter and outstanding seek
        // when every input to the currently displayed picture is identical.
        let keptSize = keepSize ? drawingSize : nil
        if !layout.sourceLoads.isEmpty, let current = item.videoComposition,
           built.videoComposition.renderSize == fullComposition?.renderSize,
           current.renderSize == (keptSize ?? previewRenderSize(for: built.videoComposition.renderSize)),
           Self.sameVideoDrawing(current, built.videoComposition) {
            item.audioMix = built.audioMix
            return true
        }
        fullComposition = built.videoComposition
        item.videoComposition = previewComposition(built.videoComposition, keeping: keptSize)
        scopeDrawingChanged?()
        drawingSize = item.videoComposition?.renderSize
        meter.invalidate()
        item.audioMix = built.audioMix
        let oneFrame = Time(built.videoComposition.frameDuration)
        if oneFrame > .zero, frame != oneFrame {
            meter.stop()
            frame = oneFrame
        }
        refreshPicture()
        return true
    }

    private func refreshPicture() {
        // An uninterrupted player already draws the new composition on
        // its next tick. A seek (including a rewind before play) may still
        // complete with an old picture. Redraw the latest logical target
        // once on the new frame grid before resuming.
        let last = Self.lastFrameStart(duration: duration, frame: frame)
        if !seeks.redrawIfBusy(at: min(time, last)), !isPlaying { seek(to: time) }
    }

    /// Only after matching the AV track mappings, URLs, source revisions,
    /// full canvas and requested preview size. No rendered buffers are kept.
    private static func sameVideoDrawing(_ current: AVVideoComposition, _ next: AVVideoComposition) -> Bool {
        guard current.instructions.count == 1, next.instructions.count == 1,
              let old = current.instructions.first as? FrameInstruction,
              let new = next.instructions.first as? FrameInstruction,
              !old.finalQuality, !new.finalQuality, old.frame == new.frame, old.sourceFrame == new.sourceFrame,
              old.timeRange.start == new.timeRange.start, old.timeRange.duration == new.timeRange.duration,
              sameSingleLayer(old, new),
              let a = current.customVideoCompositorClass, let b = next.customVideoCompositorClass,
              ObjectIdentifier(a) == ObjectIdentifier(b) else { return false }
        return current.frameDuration == next.frameDuration && current.renderScale == next.renderScale
            && current.sourceTrackIDForFrameTiming == next.sourceTrackIDForFrameTiming
            && current.colorPrimaries == next.colorPrimaries && current.colorTransferFunction == next.colorTransferFunction
            && current.colorYCbCrMatrix == next.colorYCbCrMatrix
    }

    private static func sameSingleLayer(_ old: FrameInstruction, _ new: FrameInstruction) -> Bool {
        if let plain = old.plain { return plain == new.plain }
        // Keyed effects are safe to retain: the existing instruction still
        // samples the same keys at each frame. Exclude dependent lanes and
        // segmentation, which can use state outside the clip.
        guard new.plain == nil, old.containsTweening == new.containsTweening,
              old.layers.count == 1, new.layers.count == 1,
              let a = old.layers.first, let b = new.layers.first,
              case let .track(id, orientation) = a.source,
              case let .track(nextID, nextOrientation) = b.source,
              id == nextID, orientation == nextOrientation, a.original == b.original,
              a.transition == nil, b.transition == nil, a.blend == nil, b.blend == nil,
              a.previous == nil, b.previous == nil, a.maskInputs == nil, b.maskInputs == nil else { return false }
        return PlainPlayback.sameVideoSettings(a.clip, b.clip)
    }

    private struct Layout: Equatable {
        var values: [Int64] = []
        // Compare the actual source URLs, including the order in which each stream is inserted.
        var sources: [URL] = []
        var sourceLoads: [UUID] = []
    }

    /// The composition's tracks and their pieces (which file, which part of it, where on the timeline), as
    /// numbers. The new drawing and mix point at tracks by their ids, so these must match for `update`.
    private static func layout(of built: BuiltTimeline) -> Layout {
        let composition = built.composition
        var sources: [URL] = []
        var out: [Int64] = []
        for track in composition.tracks {
            out.append(Int64(track.trackID))
            out.append(track.mediaType == .video ? 1 : 2)
            for piece in track.segments {
                let m = piece.timeMapping
                for t in [m.source.start, m.source.duration, m.target.start, m.target.duration] {
                    out.append(t.value)
                    out.append(Int64(t.timescale))
                }
                out.append(piece.isEmpty ? -1 : Int64(piece.sourceTrackID))
                if !piece.isEmpty {
                    // Never trust an unidentified segment for reuse.
                    guard let url = piece.sourceURL else { return Layout() }
                    sources.append(url)
                }
            }
            out.append(Int64.min)  // the end of a track
        }
        return Layout(values: out, sources: sources, sourceLoads: built.sourceLoads)
    }

    // Buffering is transient. Only a genuine pause should tear down the display link
    // and release queued preview rebuilds. Check the latest status after a seek, too.
    private func reconcilePause() {
        guard isPlaying, !seeks.inFlight, reverseStepper == nil, player.rate == 0,
              player.timeControlStatus == .paused, player.currentItem != nil else { return }
        finishPause()
    }

    private func discardSeeks() {
        seekGeneration += 1
        if seeks.inFlight { player.currentItem?.cancelPendingSeeks() }
        seeks = PreviewSeekQueue()
        playWhenSeekLands = false
    }

    private func stoppedPosition() -> PreviewStop? {
        PreviewStop.capture(playing: isPlaying, seeking: seeks.inFlight || playWhenSeekLands,
                            stepping: reverseStepper != nil, reverse: shuttleRate < 0, duration: duration) {
            guard let item = loadedItem, item === player.currentItem, item.status == .readyToPlay else { return nil }
            let now = item.currentTime()
            guard now.isNumeric else { return nil }
            let length = item.duration
            return (Time(now), length.isNumeric ? Time(length) : nil)
        }
    }

    /// Keep the logical out point at duration while AVPlayer displays the final drawable frame.
    /// A delayed end notification from before a restart must never stop the new run.
    private func finishPause(onlyAtBoundary: Bool = false) {
        if onlyAtBoundary && player.rate != 0 { return }
        let stopped = stoppedPosition()
        if onlyAtBoundary && stopped?.terminal != true { return }
        playWhenSeekLands = false
        if let stopped { setTime(stopped.position) }
        setPlaying(false)
        // Applying a deferred preview resize may already have requested this frame.
        if let stopped, stopped.terminal, stopped.position == duration, !seeks.inFlight { seek(to: duration) }
    }

    /// Restart immediately, even when the decoder is still finding the last frame.
    private func startForward() {
        setPlaying(true)
        if time >= duration {
            // A quick second replay can arrive while the first rewind is still decoding.
            if seeks.exactTarget != .zero { discardSeeks() }
            playWhenSeekLands = true
            seek(to: .zero)
        } else {
            playFromSelection()
        }
    }

    private func playFromSelection() {
        if let target = seeks.playbackRetarget {
            // Don't make Play wait for the last approximate picture and
            // then a second exact seek. Ignore the obsolete completion.
            discardSeeks()
            playWhenSeekLands = true
            chase(target)
        } else if seeks.inFlight {
            playWhenSeekLands = true
        } else {
            resumeAtShuttleRate()
        }
    }

    func play() {
        guard player.currentItem != nil, duration > .zero else { return }
        stopReverseStepper()
        if shuttleRate != 1 { shuttleRate = 1 }
        startForward()
    }

    func pause() {
        player.pause()
        finishPause()
    }

    /// An explicit seek or a failed decoder request owns the playhead.
    /// Sampling the player here would replace that target with the old picture.
    private func pauseKeepingTarget() {
        playWhenSeekLands = false
        player.pause()
        setPlaying(false)
    }

    private func pauseForAudioLoss() {
        guard isPlaying else { return }
        // Keep the seek so the exact reviewed frame still lands, but release playback intent.
        pause()
    }

    func togglePlay() {
        if isPlaying { pause() } else { play() }
    }

    /// Moves the playhead to exactly this time (clamped to 0...duration). Calls that come faster than the player
    /// can show frames are skipped, but the last one always lands.
    func seek(to time: Time) {
        seek(to: time, scrubbing: false)
    }

    /// As `seek`, for a finger dragging the playhead: a seek asked for while another is still on its way may show
    /// a frame up to `scrubTolerance` from its target, which the player can find much faster in long-GOP video
    /// (4K HEVC), so the picture keeps up with the finger. The playhead (`time`) is always the exact time, and
    /// once the seeks stop coming the exact frame is shown. A slow drag, where each seek lands before the next,
    /// shows every frame exactly.
    func scrub(to time: Time) {
        seek(to: time, scrubbing: true)
    }

    private func seek(to time: Time, scrubbing: Bool) {
        let target = time.clamped(.zero, duration)
        setTime(target)
        guard player.currentItem != nil else { return }
        if target == duration && isPlaying && shuttleRate > 0 {
            pauseKeepingTarget()
        }
        let last = Self.lastFrameStart(duration: duration, frame: frame)
        chase(min(target, last), scrubbing: scrubbing && target < last)
    }

    static func lastFrameStart(duration: Time, frame: Time) -> Time {
        guard duration > .zero, frame > .zero else { return .zero }
        return Time(flicks: (duration.flicks - 1) / frame.flicks * frame.flicks)
    }

    /// Frames forward (positive) or back.
    func step(by frames: Int, frameRate: FrameRate) {
        // The clock shows the frame containing a paused time. Rounding up in
        // its second half skips a frame going forward and repeats it going back.
        let from = frameRate.floor(time)
        seek(to: from + Time(flicks: Int64(frames) * frameRate.frame.flicks))
    }

    private func chase(_ target: Time, scrubbing: Bool = false, near: Bool = false, retry: Bool = true) {
        guard seeks.begin(target, scrubbing: scrubbing, near: near) else { return }
        // With the transport already running the playhead can advance between the
        // decoder landing and the main queue receiving its completion.
        if isPlaying && !playWhenSeekLands && reverseStepper == nil { seeks.invalidatePicture() }
        // A short jump can look like dozens of dropped frames. Suspend the
        // counter through the whole chase and start a fresh window on the next tick.
        // Reverse stepping deliberately seeks on every tick. Measure its
        // throughput as one continuous run, without counting skipped frames.
        if isPlaying && reverseStepper == nil { meter.stop() }
        let generation = seekGeneration
        let tolerance = near ? PlayerEngine.scrubTolerance : .zero
        // Never allow a tolerant scrub to land in the empty interval at duration.
        let remaining = Self.lastFrameStart(duration: duration, frame: frame) - target
        let after = min(tolerance, max(.zero, remaining).cm)
        player.seek(to: target.cm, toleranceBefore: tolerance, toleranceAfter: after) { [weak self] finished in
            DispatchQueue.main.async {
                guard let self = self, generation == self.seekGeneration else { return }
                if let next = self.seeks.complete() {
                    // A scrub that had to wait: the finger is moving faster than exact frames come.
                    self.chase(next.target, near: next.scrubbing && !self.isPlaying)
                } else if !finished {
                    if retry, self.player.currentItem?.status != .failed {
                        self.chase(target, retry: false)
                    } else {
                        self.pauseKeepingTarget()
                    }
                } else if near && (!self.isPlaying || self.playWhenSeekLands) {
                    self.chase(target)
                } else if self.playWhenSeekLands {
                    self.playWhenSeekLands = false
                    if self.isPlaying { self.resumeAtShuttleRate() }
                } else {
                    self.reconcilePause()
                }
            }
        }
    }

    // MARK: Shuttle (J, K, L)

    /// The speed it plays at now: 0 when stopped.
    var currentShuttleRate: Double { isPlaying ? shuttleRate : 0 }

    /// A J (backward), K (stop) or L (forward) press: again the same way doubles the speed up to 8×, the other way
    /// turns round at 1× (`Shuttle.rate`). Backward uses the player's own reverse play where this timeline allows
    /// it, else steps back frame by frame at that speed.
    func shuttle(_ key: ShuttleKey) {
        let rate = Shuttle.rate(after: currentShuttleRate, pressing: key)
        guard rate != 0, let item = player.currentItem, duration > .zero else {
            pause()
            return
        }
        stopReverseStepper()
        if rate > 0 {
            // Faster than 2× only where the item says it can.
            shuttleRate = rate > 2 && !item.canPlayFastForward ? 2 : rate
            startForward()
            return
        }
        guard time > .zero else {
            pause()
            return
        }
        shuttleRate = rate
        playWhenSeekLands = false
        if rate >= -1 ? item.canPlayReverse : item.canPlayFastReverse {
            setPlaying(true)
            playFromSelection()
        } else {
            // The stepper is set first: the player's rate going to 0 must not count as stopping.
            reverseCarry = 0
            let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.stepBackward() }
            reverseStepper = timer
            RunLoop.main.add(timer, forMode: .common)
            player.pause()
            setPlaying(true)
        }
    }

    /// Plays on at the shuttle's speed (after a seek landed or a new timeline came).
    private func resumeAtShuttleRate() {
        guard reverseStepper == nil else { return }
        if shuttleRate == 1 { player.play() } else { player.rate = Float(shuttleRate) }
    }

    private func stepBackward() {
        let perSecond = Double(Time.perSecond) / Double(max(1, frame.flicks))
        reverseCarry += abs(shuttleRate) * perSecond / 30
        let frames = Int64(reverseCarry)
        reverseCarry -= Double(frames)
        guard frames > 0 else { return }
        let target = time - Time(flicks: frames * frame.flicks)
        guard target > .zero else {
            seek(to: .zero)
            pause()
            return
        }
        seek(to: target)
    }

    private func stopReverseStepper() {
        reverseStepper?.invalidate()
        reverseStepper = nil
    }

    // MARK: Preview size

    /// The preview picture's view is this many pixels (points × screen scale). Only `.auto` uses it; a new size
    /// is applied a moment after the view stops changing (a turn of the device animates through many sizes).
    func setViewPixelSize(_ size: CGSize) {
        guard size.width >= 1, size.height >= 1, size != viewPixelSize else { return }
        viewPixelSize = size
        pendingViewSize?.cancel()
        guard previewQuality == .auto else { return }
        let work = DispatchWorkItem { [weak self] in self?.applyPreviewSize(force: false) }
        pendingViewSize = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// The size the preview draws a timeline of this size at, by the quality and the view.
    func previewRenderSize(for projectSize: CGSize) -> CGSize {
        previewQuality.renderSize(project: projectSize, viewPixels: viewPixelSize, adaptive: adaptiveScale)
    }

    /// The drawing the player gets: the built one, or a copy of it drawn smaller. The compositor works in the
    /// size it is given (placement, effect sizes, titles and masks are all fractions of the frame), so a smaller
    /// copy draws the same picture with fewer pixels.
    private func previewComposition(_ full: AVVideoComposition, keeping current: CGSize? = nil) -> AVVideoComposition {
        let size = current ?? previewRenderSize(for: full.renderSize)
        guard size != full.renderSize, let copy = full.mutableCopy() as? AVMutableVideoComposition else { return full }
        copy.renderSize = size
        return copy
    }

    /// Gives the player its drawing at the size the quality asks for now, and redraws the frame if paused.
    /// `force` false (the view's size changed): a size within `PlayerEngine.sizeSlack` of the one drawn is kept,
    /// so a panel or window being moved, or a layout settling by a few points, doesn't make a new drawing (each
    /// one redraws the picture). While playing the new size waits until playing stops, unless `whilePlaying`.
    private func applyPreviewSize(force: Bool, whilePlaying: Bool = false) {
        pendingViewSize?.cancel()
        pendingViewSize = nil
        guard let item = player.currentItem, let full = fullComposition else { return }
        let size = previewRenderSize(for: full.renderSize)
        guard let drawn = item.videoComposition?.renderSize, drawn != size else {
            previewSizeWaits = false
            return
        }
        if !force, PlayerEngine.near(size, drawn) { return }
        // The last requested size may still be deferred, or the window may have grown.
        // A lower scale can then cost MORE pixels than the composition actually playing.
        if isPlaying, !whilePlaying || size.width > drawn.width || size.height > drawn.height {
            previewSizeWaits = true
            return
        }
        previewSizeWaits = false
        item.videoComposition = previewComposition(full)
        scopeDrawingChanged?()
        drawingSize = item.videoComposition?.renderSize
        meter.invalidate()
        refreshPicture()
    }

    /// How far the view's size may move from the drawn one before the drawing follows (a share of each side).
    static let sizeSlack: CGFloat = 0.08

    static func near(_ a: CGSize, _ b: CGSize) -> Bool {
        guard b.width >= 1, b.height >= 1 else { return false }
        return abs(a.width / b.width - 1) < sizeSlack && abs(a.height / b.height - 1) < sizeSlack
    }

    /// Read the active drawing size, which can differ from the requested size until playback stops.
    @Unannounced private(set) var drawingSize: CGSize? = nil

    // MARK: Stats

    /// The compositor the player item draws with (a new timeline or preview size can bring a new one).
    private var compositorStats: RenderStats? {
        (player.currentItem?.customVideoCompositor as? Compositor)?.stats
    }

    /// Called about 60 times a second while playing; publishes at most once a second.
    private func refreshStats() {
        guard var new = meter.sample(at: ProcessInfo.processInfo.systemUptime, from: compositorStats) else { return }
        let frameSeconds = Double(frame.flicks) / Double(Time.perSecond)
        if new.targetFramesPerSecond == 0, frameSeconds > 0 {
            new.targetFramesPerSecond = abs(shuttleRate) / frameSeconds
        }
        if new != stats { stats = new }
    }

    // Publishing a value that didn't change would still redraw every view that watches the player.
    private func setTime(_ new: Time) {
        guard time != new else { return }
        time = new
        clock.time = new
        announceTime()
    }

    /// Tells the player's observers the playhead moved: at once while paused, at most
    /// `announcedTimesPerSecond` times a second while playing (the last change always gets told).
    private func announceTime() {
        let now = ProcessInfo.processInfo.systemUptime
        switch announcements.changed(at: now, playing: isPlaying) {
        case .send: objectWillChange.send()
        case .pending: break
        case .schedule(let deadline):
            DispatchQueue.main.asyncAfter(deadline: .now() + (deadline - now)) { [weak self] in
                guard let self, self.announcements.fire(deadline, at: ProcessInfo.processInfo.systemUptime) else { return }
                self.objectWillChange.send()
            }
        }
    }

    /// The playhead follows the player's time while playing.
    private func follow() {
        // During a seek the player still reports the time it is leaving. Avoid
        // asking AVFoundation for that stale clock on every display refresh.
        guard isPlaying else { return }
        if reverseStepper != nil { refreshStats(); return }
        guard !seeks.inFlight else { return }
        let now = player.currentTime()
        guard now.isNumeric else { return }
        setTime(Time(now).clamped(.zero, duration))
        refreshStats()
    }

    /// Allow two missing ticks even at the display link's minimum 30 Hz before taking over.
    static func needsPeriodicTick(lastDisplay: CFTimeInterval?, now: CFTimeInterval) -> Bool {
        guard let lastDisplay else { return true }
        return now - lastDisplay >= 2.0 / 30
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: DisplayLinkTarget { [weak self] in
            guard let self else { return }
            self.lastDisplayTick = CACurrentMediaTime()
            self.follow()
        }, selector: #selector(DisplayLinkTarget.tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastDisplayTick = nil
    }

    private func setPlaying(_ new: Bool) {
        if !new { stopReverseStepper() }
        if new { startDisplayLink() } else { stopDisplayLink() }
        if isPlaying != new {
            // The state publication also refreshes the latest time.
            announcements.cancel()
            isPlaying = new
        }
        if !new {
            meter.stop()
            if previewSizeWaits { applyPreviewSize(force: true) }
        }
    }
}

/// The display link's target (it keeps its target, so not the engine itself).
private final class DisplayLinkTarget: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func tick() { action() }
}
