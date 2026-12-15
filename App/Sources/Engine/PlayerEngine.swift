import AVFoundation
import Combine
import CoreGraphics
import EditorCore

/// Plays the timeline. Used from the main thread.
final class PlayerEngine: ObservableObject {
    let player: AVPlayer
    /// The playhead. While playing it follows the player (about 60 times a second, so the timeline scrolling
    /// under it is as smooth as a 60 fps picture); a seek sets it at once.
    @Published private(set) var time: Time = .zero
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var duration: Time = .zero
    /// How smoothly it played over about the last second; refreshed once a second while playing.
    @Published private(set) var stats = PlaybackStats()
    /// How large the preview draws its frames. Only the player's copy of the timeline is drawn smaller; export
    /// uses the builder's, at the project's size. Changing it redraws the frame on screen.
    var previewQuality: PreviewQuality {
        didSet { if previewQuality != oldValue { applyPreviewSize() } }
    }

    /// One frame of the loaded timeline.
    private(set) var frame: Time = FrameRate.fps30.frame
    /// The J/K/L shuttle's speed while playing: 1 for normal play, 2, 4, 8 faster, negative backward (`shuttle`).
    @Published private(set) var shuttleRate: Double = 1
    /// Steps the playhead back frame by frame while shuttling backward on a timeline the player can't play
    /// backward itself; nil otherwise.
    private var reverseStepper: Timer?
    /// The part of a frame the stepper owes from its last tick.
    private var reverseCarry: Double = 0
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var rateObservation: NSKeyValueObservation?
    /// How the loaded timeline's files are laid out in time (`layout(of:)`), so `update` can tell whether a new
    /// timeline only draws or mixes differently.
    private var loadedLayout: [Int64] = []
    /// The loaded timeline's drawing as built, at the project's size; the player gets a copy at the preview size.
    private var fullComposition: AVVideoComposition?
    /// The preview picture's size on the screen in pixels (`setViewPixelSize`), for `PreviewQuality.auto`.
    private var viewPixelSize: CGSize?
    private var pendingViewSize: DispatchWorkItem?
    private var lastStats: TimeInterval = 0

    // The chased seek: one seek in flight, and the newest target that came in meanwhile.
    private var seekInFlight = false
    private var pendingSeek: CMTime?
    /// The pending seek came from `scrub`: it may land near its target rather than on it.
    private var pendingIsScrub = false
    /// The last seek that landed was a near one: once nothing else waits, the exact frame is asked for.
    private var landedNear: CMTime?
    /// How far a scrub's in-between seek may land from its target, either way: room to show a frame the decoder
    /// can reach quickly (near a key frame) instead of decoding up to the exact one.
    static let scrubTolerance = CMTime(value: 1, timescale: 4)
    /// Goes up with every new timeline, so a seek that belonged to the one before is ignored when it reports back.
    private var seekGeneration = 0
    /// Playing from the end starts only once the jump back to the start has landed, or the player would stop at
    /// the end again straight away.
    private var playWhenSeekLands = false

    init(previewQuality: PreviewQuality = .saved) {
        self.previewQuality = previewQuality
        player = AVPlayer()
        player.actionAtItemEnd = .pause
        // The media is on the device: waiting to buffer more would only delay the start; the compositor draws on
        // demand anyway.
        player.automaticallyWaitsToMinimizeStalling = false
        // Sound plays with the silent switch on, as in any video app. Not being able to set it is no reason to stop.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])

        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 60),
                                                      queue: DispatchQueue.main) { [weak self] now in
            guard let self = self else { return }
            // Paused, the playhead is what the last seek asked for; during a seek the player still reports the
            // time it is leaving.
            guard self.isPlaying, !self.seekInFlight, self.reverseStepper == nil, now.isNumeric else { return }
            self.setTime(Time(now).clamped(.zero, self.duration))
            self.refreshStats()
        }

        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil,
                                                             queue: OperationQueue.main) { [weak self] note in
            guard let self = self, let item = note.object as? AVPlayerItem, item === self.player.currentItem else {
                return
            }
            self.playWhenSeekLands = false
            self.setPlaying(false)
            self.setTime(self.duration)
        }

        // The player stopping by itself (a phone call, another app taking the sound).
        rateObservation = player.observe(\.rate, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                // The rate as it is now, not as it was when this was sent: a new timeline loaded while playing
                // may stop the player for a moment.
                guard self.isPlaying, !self.playWhenSeekLands, self.reverseStepper == nil, self.player.rate == 0 else { return }
                self.setPlaying(false)
            }
        }
    }

    deinit {
        if let timeObserver = timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver = endObserver { NotificationCenter.default.removeObserver(endObserver) }
        rateObservation?.invalidate()
    }

    /// Shows a newly built timeline and keeps the playhead where it was (at the new end if the timeline got
    /// shorter). nil: nothing to play. Keeps playing if it was playing.
    func load(_ built: BuiltTimeline?) {
        let wasPlaying = isPlaying
        // Seeks of the timeline before this one no longer count.
        seekGeneration += 1
        seekInFlight = false
        pendingSeek = nil
        pendingIsScrub = false
        landedNear = nil
        playWhenSeekLands = false

        guard let built = built else {
            loadedLayout = []
            fullComposition = nil
            player.pause()
            player.replaceCurrentItem(with: nil)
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
        // Decoding stays about a second ahead: enough to play smoothly from local files, little enough that a
        // seek or a new timeline doesn't throw away much decoding work (0, the default, lets the player choose,
        // which is tuned for streaming).
        item.preferredForwardBufferDuration = 1

        let oneFrame = Time(built.videoComposition.frameDuration)
        frame = oneFrame > .zero ? oneFrame : FrameRate.fps30.frame
        duration = built.duration
        loadedLayout = PlayerEngine.layout(of: built.composition)
        player.replaceCurrentItem(with: item)

        let kept = time.clamped(.zero, duration)
        seek(to: kept)
        if wasPlaying {
            if kept < duration {
                resumeAtShuttleRate()
            } else {
                player.pause()
                setPlaying(false)
            }
        }
    }

    /// Shows a rebuilt timeline that plays the same pieces of the same files at the same times as the loaded one
    /// (only how frames are drawn or the sound is mixed changed: a clip's scale, colour, volume… while a slider
    /// is dragged). Only the drawing and the mix are swapped, so the player keeps its item, its time and its
    /// playing, and doesn't flash or stall as with `load`. Paused, the frame on screen is drawn again. False, and
    /// nothing changes, when the timeline is laid out differently: `load` it instead.
    @discardableResult
    func update(_ built: BuiltTimeline) -> Bool {
        guard let item = player.currentItem, built.duration == duration,
              !loadedLayout.isEmpty, PlayerEngine.layout(of: built.composition) == loadedLayout else { return false }
        fullComposition = built.videoComposition
        item.videoComposition = previewComposition(built.videoComposition)
        item.audioMix = built.audioMix
        let oneFrame = Time(built.videoComposition.frameDuration)
        if oneFrame > .zero { frame = oneFrame }
        if !isPlaying { seek(to: time) }
        return true
    }

    /// The composition's tracks and their pieces (which file, which part of it, where on the timeline), as
    /// numbers. The new drawing and mix point at tracks by their ids, so these must match for `update`.
    private static func layout(of composition: AVComposition) -> [Int64] {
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
                out.append(Int64(piece.sourceURL?.path.hashValue ?? 0))
            }
            out.append(Int64.min)  // the end of a track
        }
        return out
    }

    /// From the start when the playhead is at the end.
    func play() {
        guard player.currentItem != nil, duration > .zero else { return }
        stopReverseStepper()
        shuttleRate = 1
        if time >= duration {
            setPlaying(true)
            playWhenSeekLands = true
            seek(to: .zero)
        } else {
            setPlaying(true)
            if !playWhenSeekLands { player.play() }
        }
    }

    func pause() {
        playWhenSeekLands = false
        player.pause()
        setPlaying(false)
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
        // Asked for its very end, the player shows nothing: the last frame starts one frame earlier.
        let lastFrame = max(.zero, duration - frame)
        chase(min(target, lastFrame).cm, scrubbing: scrubbing)
    }

    /// Frames forward (positive) or back.
    func step(by frames: Int, frameRate: FrameRate) {
        let from = frameRate.snap(time)
        seek(to: from + Time(flicks: Int64(frames) * frameRate.frame.flicks))
    }

    private func chase(_ target: CMTime, scrubbing: Bool = false, near: Bool = false) {
        if seekInFlight {
            pendingSeek = target
            pendingIsScrub = scrubbing
            return
        }
        seekInFlight = true
        let generation = seekGeneration
        let tolerance = near ? PlayerEngine.scrubTolerance : .zero
        player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self, generation == self.seekGeneration else { return }
                self.seekInFlight = false
                self.landedNear = near ? target : nil
                if let next = self.pendingSeek {
                    // A scrub that had to wait: the finger is moving faster than exact frames come.
                    let scrubbing = self.pendingIsScrub
                    self.pendingSeek = nil
                    self.pendingIsScrub = false
                    self.chase(next, scrubbing: scrubbing, near: scrubbing)
                } else if let exact = self.landedNear, !self.isPlaying {
                    // The scrub stopped on a near frame: now the exact one (playing on from there needs none).
                    self.landedNear = nil
                    self.chase(exact)
                } else if self.playWhenSeekLands {
                    self.playWhenSeekLands = false
                    if self.isPlaying { self.resumeAtShuttleRate() }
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
            setPlaying(true)
            if time >= duration {
                playWhenSeekLands = true
                seek(to: .zero)
            } else if !playWhenSeekLands {
                resumeAtShuttleRate()
            }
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
            player.rate = Float(rate)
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
        let work = DispatchWorkItem { [weak self] in self?.applyPreviewSize() }
        pendingViewSize = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// The size the preview draws a timeline of this size at, by the quality and the view.
    func previewRenderSize(for projectSize: CGSize) -> CGSize {
        previewQuality.renderSize(project: projectSize, viewPixels: viewPixelSize)
    }

    /// The drawing the player gets: the built one, or a copy of it drawn smaller. The compositor works in the
    /// size it is given (placement, effect sizes, titles and masks are all fractions of the frame), so a smaller
    /// copy draws the same picture with fewer pixels.
    private func previewComposition(_ full: AVVideoComposition) -> AVVideoComposition {
        let size = previewRenderSize(for: full.renderSize)
        guard size != full.renderSize, let copy = full.mutableCopy() as? AVMutableVideoComposition else { return full }
        copy.renderSize = size
        return copy
    }

    /// Gives the player its drawing at the size the quality asks for now, and redraws the frame if paused.
    private func applyPreviewSize() {
        pendingViewSize?.cancel()
        pendingViewSize = nil
        guard let item = player.currentItem, let full = fullComposition else { return }
        let size = previewRenderSize(for: full.renderSize)
        guard item.videoComposition?.renderSize != size else { return }
        item.videoComposition = previewComposition(full)
        if !isPlaying { seek(to: time) }
    }

    // MARK: Stats

    /// The compositor the player item draws with (a new timeline or preview size can bring a new one).
    private var compositorStats: RenderStats? {
        (player.currentItem?.customVideoCompositor as? Compositor)?.stats
    }

    /// Called about 60 times a second while playing; publishes at most once a second.
    private func refreshStats() {
        guard let counter = compositorStats else { return }
        let now = ProcessInfo.processInfo.systemUptime
        counter.setPlaying(true, now: now)
        guard now - lastStats >= 1 else { return }
        lastStats = now
        var new = counter.take(now: now)
        let frameSeconds = Double(frame.flicks) / Double(Time.perSecond)
        if frameSeconds > 0 { new.targetFramesPerSecond = abs(shuttleRate) / frameSeconds }
        if new != stats { stats = new }
    }

    // Publishing a value that didn't change would still redraw every view that watches the player.
    private func setTime(_ new: Time) {
        if time != new { time = new }
    }

    private func setPlaying(_ new: Bool) {
        if !new { stopReverseStepper() }
        if isPlaying != new { isPlaying = new }
        if new {
            // The first second's numbers start now, not at the last refresh.
            lastStats = ProcessInfo.processInfo.systemUptime
        } else {
            compositorStats?.setPlaying(false)
        }
    }
}
