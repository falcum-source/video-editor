import AVFoundation
import Combine
import EditorCore

/// Plays the timeline. Used from the main thread.
final class PlayerEngine: ObservableObject {
    let player: AVPlayer
    /// The playhead. While playing it follows the player (about 30 times a second); a seek sets it at once.
    @Published private(set) var time: Time = .zero
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var duration: Time = .zero

    /// One frame of the loaded timeline.
    private var frame: Time = FrameRate.fps30.frame
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var rateObservation: NSKeyValueObservation?

    // The chased seek: one seek in flight, and the newest target that came in meanwhile.
    private var seekInFlight = false
    private var pendingSeek: CMTime?
    /// Goes up with every new timeline, so a seek that belonged to the one before is ignored when it reports back.
    private var seekGeneration = 0
    /// Playing from the end starts only once the jump back to the start has landed, or the player would stop at
    /// the end again straight away.
    private var playWhenSeekLands = false

    init() {
        player = AVPlayer()
        player.actionAtItemEnd = .pause
        player.automaticallyWaitsToMinimizeStalling = false
        // Sound plays with the silent switch on, as in any video app. Not being able to set it is no reason to stop.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])

        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30),
                                                      queue: DispatchQueue.main) { [weak self] now in
            guard let self = self else { return }
            // Paused, the playhead is what the last seek asked for; during a seek the player still reports the
            // time it is leaving.
            guard self.isPlaying, !self.seekInFlight, now.isNumeric else { return }
            self.setTime(Time(now).clamped(.zero, self.duration))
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
                guard self.isPlaying, !self.playWhenSeekLands, self.player.rate == 0 else { return }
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
        playWhenSeekLands = false

        guard let built = built else {
            player.pause()
            player.replaceCurrentItem(with: nil)
            setPlaying(false)
            duration = .zero
            setTime(.zero)
            return
        }

        // A copy: the builder's composition must not change under a player that is showing it.
        let item = AVPlayerItem(asset: built.composition.copy() as? AVAsset ?? built.composition)
        item.videoComposition = built.videoComposition
        item.audioMix = built.audioMix
        item.audioTimePitchAlgorithm = .spectral

        let oneFrame = Time(built.videoComposition.frameDuration)
        frame = oneFrame > .zero ? oneFrame : FrameRate.fps30.frame
        duration = built.duration
        player.replaceCurrentItem(with: item)

        let kept = time.clamped(.zero, duration)
        seek(to: kept)
        if wasPlaying {
            if kept < duration {
                player.play()
            } else {
                player.pause()
                setPlaying(false)
            }
        }
    }

    /// From the start when the playhead is at the end.
    func play() {
        guard player.currentItem != nil, duration > .zero else { return }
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
        let target = time.clamped(.zero, duration)
        setTime(target)
        guard player.currentItem != nil else { return }
        // Asked for its very end, the player shows nothing: the last frame starts one frame earlier.
        let lastFrame = max(.zero, duration - frame)
        chase(min(target, lastFrame).cm)
    }

    /// Frames forward (positive) or back.
    func step(by frames: Int, frameRate: FrameRate) {
        let from = frameRate.snap(time)
        seek(to: from + Time(flicks: Int64(frames) * frameRate.frame.flicks))
    }

    private func chase(_ target: CMTime) {
        if seekInFlight {
            pendingSeek = target
            return
        }
        seekInFlight = true
        let generation = seekGeneration
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self, generation == self.seekGeneration else { return }
                self.seekInFlight = false
                if let next = self.pendingSeek {
                    self.pendingSeek = nil
                    self.chase(next)
                } else if self.playWhenSeekLands {
                    self.playWhenSeekLands = false
                    if self.isPlaying { self.player.play() }
                }
            }
        }
    }

    // Publishing a value that didn't change would still redraw every view that watches the player.
    private func setTime(_ new: Time) {
        if time != new { time = new }
    }

    private func setPlaying(_ new: Bool) {
        if isPlaying != new { isPlaying = new }
    }
}
