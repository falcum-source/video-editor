import CoreGraphics
import EditorCore
import Foundation
import os

/// How large the preview draws its frames. Only the player's copy of the timeline is drawn smaller: export always
/// draws at the project's size. Saved on the device (UserDefaults), not in the project.
enum PreviewQuality: String, CaseIterable, Identifiable, Codable, Sendable {
    /// The project's own size.
    case full
    /// Half as wide and high (a quarter of the pixels).
    case half
    /// A quarter as wide and high.
    case quarter
    /// About as many pixels as the preview shows on the screen, never more than the project's.
    case auto

    var id: String { rawValue }

    var title: String {
        switch self {
        case .full: return "Full"
        case .half: return "Half"
        case .quarter: return "Quarter"
        case .auto: return "Automatic"
        }
    }

    /// The size frames are drawn at for a project of `project` pixels, when the preview picture takes up
    /// `viewPixels` on the screen (nil: not known yet, then `.auto` draws the project's size). Never larger than
    /// the project, always even (video frames are made of 2×2 colour blocks) and at least 16 pixels a side.
    /// `adaptive`: `.auto` only, the adaptive quality's share of that size (PerformanceMonitor.swift; 1: none). It
    /// never takes the picture below a quarter of the project's size, or below the view's size if that is smaller.
    func renderSize(project: CGSize, viewPixels: CGSize?, adaptive: CGFloat = 1) -> CGSize {
        guard project.width >= 1, project.height >= 1 else { return project }
        let scale: CGFloat
        switch self {
        case .full: return project
        case .half: scale = 0.5
        case .quarter: scale = 0.25
        case .auto:
            // Even before the first view measurement, respect pressure
            // from the system or another open editor. Otherwise the new
            // player first allocates full-resolution buffers under load.
            let fitted: CGFloat
            if let view = viewPixels, view.width >= 1, view.height >= 1 {
                fitted = min(view.width / project.width, view.height / project.height)
            } else {
                fitted = 1
            }
            // Nearly the project's size: drawing it whole costs little more and saves scaling it twice.
            let usual = fitted >= 0.9 ? 1 : fitted
            guard adaptive < 1, adaptive > 0 else { scale = usual; break }
            scale = max(usual * adaptive, min(usual, 0.25))
        }
        return PreviewQuality.scaled(project, by: scale)
    }

    static func scaled(_ size: CGSize, by scale: CGFloat) -> CGSize {
        guard scale < 1, scale > 0 else { return size }
        func side(_ v: CGFloat) -> CGFloat { min(v, max(16, (v * scale / 2).rounded() * 2)) }
        return CGSize(width: side(size.width), height: side(size.height))
    }

    private static let key = "previewQuality"

    /// The quality chosen last on this device; `.auto` until one is chosen.
    static var saved: PreviewQuality {
        get { UserDefaults.standard.string(forKey: key).flatMap(PreviewQuality.init(rawValue:)) ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}

/// How smoothly the preview has been playing, for a small overlay. Measured on the frames the compositor draws.
struct PlaybackStats: Equatable, Sendable {
    /// Frames drawn per second over the last measurement (about one second while playing).
    var framesPerSecond: Double = 0
    /// How long a frame took from the moment it was asked for until it was ready (graphics chip included), in
    /// milliseconds, averaged over the same stretch.
    var averageRenderMilliseconds: Double = 0
    /// Frames of the timeline the player skipped at normal speed, since the timeline was loaded.
    var droppedFrames: Int = 0
    /// Frames drawn since the timeline was loaded.
    var framesDrawn: Int = 0
    /// The slowest frame of the same stretch, asked-for to ready, in milliseconds (the average hides a single slow
    /// frame, which is what is seen as a stutter). Frames are prepared a few ahead, so one can take somewhat longer
    /// than a frame's time and still be on time; `droppedFrames` says whether frames were skipped.
    var slowestRenderMilliseconds: Double = 0
    /// Expected compositor draws per second. A reused picture needs just
    /// one draw. Otherwise PlayerEngine supplies the project rate × speed.
    var targetFramesPerSecond: Double = 0
}

let frameTimingLog = Logger(subsystem: "com.destinovacall.editor", category: "frame-timing")

/// Counts what the compositor draws, from several threads. Cheap: a lock and a few additions per frame.
final class RenderStats: @unchecked Sendable {
    /// Logs every frame's time (Console app, category "frame-timing"). On with the launch argument
    /// `-debugFrameTiming YES` or the same UserDefaults key.
    static let logsEachFrame = UserDefaults.standard.bool(forKey: "debugFrameTiming")

    private let lock = NSLock()
    private var windowStart: TimeInterval
    private var windowFrames = 0
    private var windowSeconds = 0.0
    private var windowSlowest = 0.0
    private var dropped = 0
    private var drawn = 0
    /// Highest composition time requested in normal playback. A bit set n positions
    /// back means that a skipped frame can still arrive out of order in this sample.
    private var last: Time?
    private var missing: UInt64 = 0
    private var playingSince: TimeInterval?
    private var countingDrops = false
    private var repeatedFrame: Time?
    private var fullRate = false
    private var firstGap = true

    init(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        windowStart = now
    }

    /// Playing started or stopped. Starting begins a new measurement.
    func setPlaying(_ on: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime, countingDrops: Bool = true) {
        lock.lock(); defer { lock.unlock() }
        guard on != (playingSince != nil) else { return }
        playingSince = on ? now : nil
        self.countingDrops = on && countingDrops
        missing = 0
        last = nil
        repeatedFrame = nil
        fullRate = false
        firstGap = true
        if on {
            windowStart = now
            windowFrames = 0
            windowSeconds = 0
            windowSlowest = 0
        }
    }

    /// Ignore scrubbing, reverse and shuttle skips. Keep a bounded history of
    /// gaps so a late or duplicate request can't move the frontier backwards.
    func asked(_ time: Time, frame: Time, sourceFrame: Time? = nil, began: TimeInterval = .infinity) {
        lock.lock(); defer { lock.unlock() }
        guard countingDrops, let playingSince, began >= playingSince, frame > .zero else { return }
        guard let last else { self.last = time; return }
        let delta = time - last
        guard delta < Time(seconds: 1) else {
            // A jump, not a second's worth of dropped frames.
            self.last = time
            missing = 0
            return
        }
        // Untweened instructions let AVFoundation reuse a picture. Count
        // holes in the source cadence only while actual requests agree.
        // Some devices still redraw every project tick. One intervening
        // request restores that budget for the rest of this run.
        var steps = Int((Double(delta.flicks) / Double(frame.flicks)).rounded())
        if !fullRate, let sourceFrame, sourceFrame > frame {
            let stride = Int(sourceFrame.flicks / frame.flicks)
            if steps != 0 {
                if steps % stride == 0 {
                    repeatedFrame = sourceFrame
                    steps /= stride
                } else if firstGap && steps > 0 && steps < stride {
                    // A seek can start partway through the first held frame.
                    steps = 1
                } else {
                    fullRate = true
                    repeatedFrame = nil
                    missing = 0
                }
                firstGap = false
            }
        } else if repeatedFrame != nil {
            repeatedFrame = nil
            missing = 0
        }
        if steps > 0 {
            self.last = time
            missing <<= steps
            if steps > 1 {
                dropped += steps - 1
                // Mark the holes at distances 1..<steps. Swift shifts beyond
                // the width to zero, so a large gap fills all 63 prior slots.
                missing |= (UInt64.max << 1) & ~(UInt64.max << steps)
            }
        } else if steps < 0, steps > -UInt64.bitWidth {
            let bit = UInt64(1) << -steps
            if missing & bit != 0 {
                missing &= ~bit
                dropped -= 1
            }
        }
    }

    /// A completed frame always counts toward the lifetime total. Don't
    /// charge a paused scrub or work queued before a seek to the next run.
    func drew(_ time: Time, seconds: Double, began: TimeInterval = .infinity) {
        lock.lock()
        if let playingSince, began >= playingSince {
            windowFrames += 1
            windowSeconds += seconds
            windowSlowest = max(windowSlowest, seconds)
        }
        drawn += 1
        let dropped = self.dropped
        lock.unlock()
        if RenderStats.logsEachFrame {
            frameTimingLog.debug("frame \(time.seconds, format: .fixed(precision: 3)) s: \(seconds * 1000, format: .fixed(precision: 2)) ms, \(dropped) dropped")
        }
    }

    /// The numbers since the last call (frames per second, average time) and in all (dropped, drawn).
    func take(now: TimeInterval = ProcessInfo.processInfo.systemUptime, excludingWait: TimeInterval = 0) -> PlaybackStats {
        lock.lock(); defer { lock.unlock() }
        missing = 0 // Published drop totals must remain monotonic.
        let span = now - windowStart - excludingWait
        var out = PlaybackStats(droppedFrames: dropped, framesDrawn: drawn, slowestRenderMilliseconds: windowSlowest * 1000)
        if let repeatedFrame { out.targetFramesPerSecond = Double(Time.perSecond) / Double(repeatedFrame.flicks) }
        if span > 0 { out.framesPerSecond = Double(windowFrames) / span }
        if windowFrames > 0 { out.averageRenderMilliseconds = windowSeconds / Double(windowFrames) * 1000 }
        windowStart = now
        windowFrames = 0
        windowSeconds = 0
        windowSlowest = 0
        return out
    }
}

/// Main-thread sampler. Looking up the AVPlayerItem compositor and locking its counters
/// on each display refresh is unnecessary when readings span a whole second.
final class PlaybackMeter {
    private weak var active: RenderStats?
    private var nextSample = -TimeInterval.infinity
    private var needsLookup = true
    private var rate = 1.0
    private var waitingSince: TimeInterval?
    private var excludedWait: TimeInterval = 0
    private(set) var startedAt: TimeInterval?

    /// AVPlayer can keep playback intent while the decoder buffers.
    /// Count one second of actual playback per window. A frozen clock
    /// is neither evidence of a slow compositor nor a quiet second
    /// during which we can afford larger buffers.
    func setWaiting(_ waiting: Bool, at now: TimeInterval) {
        if waiting {
            if waitingSince == nil { waitingSince = now }
        } else if let since = waitingSince {
            waitingSince = nil
            guard active != nil else { return }
            let wait = max(0, now - since)
            excludedWait += wait
            nextSample += wait
        }
    }

    /// Changing speed doesn't necessarily change isPlaying. End the old
    /// measurement before the player issues requests at the new rate.
    func setRate(_ new: Double) {
        guard rate != new else { return }
        stop()
        rate = new
    }

    /// A composition change can replace the counter asynchronously.
    func invalidate() { needsLookup = true }

    func stop() {
        active?.setPlaying(false)
        active = nil
        excludedWait = 0
        startedAt = nil
        invalidate()
    }

    func sample(at now: TimeInterval, from source: @autoclosure () -> RenderStats?) -> PlaybackStats? {
        guard waitingSince == nil, needsLookup || now >= nextSample else { return nil }
        needsLookup = false
        guard let counter = source() else {
            stop()
            needsLookup = false
            nextSample = now + 0.1
            return nil
        }
        guard counter === active else {
            nextSample = now + 1
            active?.setPlaying(false)
            active = counter
            excludedWait = 0
            startedAt = now
            counter.setPlaying(true, now: now, countingDrops: rate == 1)
            return nil
        }
        guard now >= nextSample else { return nil }
        nextSample = now + 1
        defer { excludedWait = 0 }
        return counter.take(now: now, excludingWait: excludedWait)
    }
}
