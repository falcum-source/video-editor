import Foundation

// The preview's "Automatic" quality, made adaptive: the pure decision part. The engine (PerformanceMonitor.swift)
// feeds it the player's once-a-second playback numbers and the device's conditions (heat, Low Power Mode, memory
// warnings); this decides how much smaller than usual the preview draws, with room on both sides so it doesn't
// switch back and forth. Times are seconds on any steady clock (the engine uses the system's uptime).

/// How hot the device says it is (Apple's `ProcessInfo.ThermalState`, as plain values).
public enum DeviceHeat: Int, Comparable, Codable, Sendable, CaseIterable {
    case nominal, fair, serious, critical

    public static func < (a: DeviceHeat, b: DeviceHeat) -> Bool { a.rawValue < b.rawValue }
}

/// One measurement of how smoothly the preview played, about a second long (the engine's `PlaybackStats`).
public struct PlaybackSample: Equatable, Sendable {
    /// Frames drawn per second over the measurement.
    public var framesPerSecond: Double
    /// The rate the player wants (the project's frame rate at normal speed); 0 when not known.
    public var targetFramesPerSecond: Double
    /// Asked-for to ready, averaged over the measurement, in milliseconds.
    public var averageRenderMilliseconds: Double
    /// The slowest frame of the measurement, in milliseconds.
    public var slowestRenderMilliseconds: Double
    /// Frames skipped so far: counted since the drawing was last swapped, so it can start again from 0.
    public var droppedFrames: Int
    /// Frames drawn so far, counted the same way.
    public var framesDrawn: Int

    public init(framesPerSecond: Double, targetFramesPerSecond: Double, averageRenderMilliseconds: Double,
                slowestRenderMilliseconds: Double = 0, droppedFrames: Int = 0, framesDrawn: Int = 0) {
        self.framesPerSecond = framesPerSecond
        self.targetFramesPerSecond = targetFramesPerSecond
        self.averageRenderMilliseconds = averageRenderMilliseconds
        self.slowestRenderMilliseconds = slowestRenderMilliseconds
        self.droppedFrames = droppedFrames
        self.framesDrawn = framesDrawn
    }
}

/// Decides the automatic preview's level: 0 draws as usual, each level above draws smaller (`scale`). Lowered
/// after about a second of dropped or late frames, raised again one level at a time after a calm stretch, which
/// grows each time a raise had to be taken back soon (so a timeline that is just too heavy settles instead of
/// switching every few seconds). Heat, Low Power Mode and a memory warning set a lowest level of their own.
public struct AdaptivePreviewPolicy: Equatable, Sendable {
    /// Why the level last changed.
    public enum Reason: String, Codable, Sendable {
        /// It hasn't changed.
        case none
        /// Frames were skipped while playing.
        case droppedFrames
        /// Frames took longer than a frame's time to draw.
        case slowFrames
        /// It played calmly long enough to try a sharper picture.
        case recovered
        /// The device is hot (serious or critical).
        case heat
        /// Low Power Mode is on.
        case lowPower
        /// The system warned that memory is short.
        case memory
        /// Heat, Low Power Mode or a memory warning is over.
        case conditionsEased
    }

    public struct Settings: Equatable, Sendable {
        /// The size each level draws at, against the usual automatic size; level 0 is 1.
        public var scales: [Double] = [1, 0.75, 0.5, 0.375]
        /// Seconds of struggling that lower a level.
        public var lowerAfter: Double = 1
        /// Seconds of calm playing that raise a level (to begin with).
        public var raiseAfter: Double = 8
        /// The longest that wait grows to.
        public var longestRaiseAfter: Double = 64
        /// A lowering this soon after a raise doubles the wait for the next raise.
        public var flapWindow: Double = 20
        /// After a change, the measurements of this long are left out: they are partly of the size before.
        public var settle: Double = 1.5
        /// How long a memory warning holds the preview a level down.
        public var memoryHold: Double = 30
        /// Skipped frames a second that are let pass (a seek's or a cut's single skip).
        public var droppedPerSecondAllowed: Double = 1
        /// Fewer frames a second than this share of the wanted rate is struggling.
        public var shortfall: Double = 0.9
        /// An average drawing time over this share of a frame's time is struggling.
        public var overBudget: Double = 1
        /// Raising waits for an average drawing time under this share of a frame's time: the level above draws
        /// about 1.8 times the pixels, so it needs that much room.
        public var headroom: Double = 0.55

        public init() {}
    }

    public let settings: Settings
    /// The level the measurements alone ask for.
    public private(set) var performanceLevel = 0
    public private(set) var heat: DeviceHeat = .nominal
    public private(set) var lowPower = false
    /// Until when a memory warning holds the level down; nil when none does.
    public private(set) var memoryHeldUntil: Double?
    /// Why the level last changed, and when (nil: never).
    public private(set) var reason: Reason = .none
    public private(set) var changedAt: Double?
    /// The wait for the next raise, grown by raises taken back soon.
    public private(set) var currentRaiseAfter: Double

    private var struggling = 0.0
    private var calm = 0.0
    private var settleUntil = -Double.infinity
    private var lastSampleAt: Double?
    private var lastDropped = 0
    private var lastDrawn = 0
    private var lastRaisedAt: Double?

    public init(settings: Settings = Settings()) {
        self.settings = settings
        currentRaiseAfter = settings.raiseAfter
    }

    /// The highest level there is.
    public var maxLevel: Int { max(0, settings.scales.count - 1) }

    /// The lowest level the device's conditions allow.
    public var floorLevel: Int {
        var floor = 0
        if heat >= .serious { floor = max(floor, heat == .critical ? 2 : 1) }
        if lowPower { floor = max(floor, 1) }
        if memoryHeldUntil != nil { floor = max(floor, 1) }
        return min(floor, maxLevel)
    }

    /// The level the preview draws at.
    public var level: Int { min(maxLevel, max(performanceLevel, floorLevel)) }

    /// The size it draws at, against the usual automatic size (1 at level 0).
    public var scale: Double { settings.scales.isEmpty ? 1 : settings.scales[level] }

    /// Background work (thumbnails, waveforms, analysis, render cache) should wait: the device is hot.
    public var pausesBackgroundWork: Bool { heat >= .serious }

    // MARK: Playing

    /// Playing started (at normal speed). Its first measurement is left out: the decoders are starting up.
    public mutating func playbackStarted(at now: Double) {
        struggling = 0
        calm = 0
        lastSampleAt = now
        settleUntil = max(settleUntil, now + settings.settle)
    }

    /// Playing stopped, or went to another speed: what was counted towards a change is forgotten.
    public mutating func playbackStopped() {
        struggling = 0
        calm = 0
        lastSampleAt = nil
    }

    /// A measurement taken while playing at normal speed. True when the level changed.
    @discardableResult
    public mutating func observe(_ sample: PlaybackSample, at now: Double) -> Bool {
        // The counters start again with a new drawing (a new timeline, a new size): what was skipped since is all new.
        let dropped: Int
        if sample.droppedFrames < lastDropped || sample.framesDrawn < lastDrawn {
            dropped = max(0, sample.droppedFrames)
        } else {
            dropped = sample.droppedFrames - lastDropped
        }
        lastDropped = sample.droppedFrames
        lastDrawn = sample.framesDrawn
        let interval = lastSampleAt.map { min(2, max(0.25, now - $0)) } ?? 1
        lastSampleAt = now
        let expired = expireMemoryHold(at: now)

        guard now >= settleUntil, sample.targetFramesPerSecond > 0, sample.targetFramesPerSecond.isFinite else {
            return expired
        }
        let budget = 1000 / sample.targetFramesPerSecond
        let droppedPerSecond = Double(dropped) / interval
        let average = sample.averageRenderMilliseconds.isFinite ? sample.averageRenderMilliseconds : 0
        let fps = sample.framesPerSecond.isFinite ? sample.framesPerSecond : 0
        let dropping = droppedPerSecond > settings.droppedPerSecondAllowed
            || (fps > 0 && fps < sample.targetFramesPerSecond * settings.shortfall)
        let slow = average > budget * settings.overBudget

        if dropping || slow {
            calm = 0
            struggling += interval
            // A little under the full second: measurements come about a second apart, never exactly.
            guard struggling >= settings.lowerAfter * 0.9, level < maxLevel else { return expired }
            struggling = 0
            if let raised = lastRaisedAt, now - raised < settings.flapWindow {
                currentRaiseAfter = min(settings.longestRaiseAfter, currentRaiseAfter * 2)
            } else {
                currentRaiseAfter = settings.raiseAfter
            }
            lastRaisedAt = nil
            // From the level it draws at now, whatever held it there.
            let before = level
            performanceLevel = min(maxLevel, before + 1)
            changed(from: before, reason: dropping ? .droppedFrames : .slowFrames, at: now)
            return true
        }

        struggling = 0
        let quiet = dropped == 0 && average < budget * settings.headroom
            && (fps <= 0 || fps >= sample.targetFramesPerSecond * 0.97)
        guard quiet else { return expired }
        calm += interval
        // Only a level the measurements set is raised: under a floor, the playing says nothing about the level above.
        guard calm >= currentRaiseAfter * 0.95, performanceLevel > floorLevel else { return expired }
        calm = 0
        let before = level
        performanceLevel -= 1
        lastRaisedAt = now
        changed(from: before, reason: .recovered, at: now)
        return true
    }

    // MARK: Conditions

    /// The device's heat and Low Power Mode, whenever either may have changed. True when the level changed.
    @discardableResult
    public mutating func setConditions(heat: DeviceHeat, lowPower: Bool, at now: Double) -> Bool {
        let before = level
        let hotter = heat > self.heat, savingNow = lowPower && !self.lowPower
        self.heat = heat
        self.lowPower = lowPower
        _ = expireMemoryHold(at: now)
        guard level != before else { return false }
        let reason: Reason = level < before ? .conditionsEased : hotter ? .heat : savingNow ? .lowPower : .heat
        changed(from: before, reason: reason, at: now)
        return true
    }

    /// The system warned that memory is short: a level down for a while (smaller frames, smaller buffers). True
    /// when the level changed.
    @discardableResult
    public mutating func memoryWarning(at now: Double) -> Bool {
        let before = level
        memoryHeldUntil = now + settings.memoryHold
        guard level != before else { return false }
        changed(from: before, reason: .memory, at: now)
        return true
    }

    /// Lets a memory warning's hold run out (the engine calls this when it may have). True when the level changed.
    @discardableResult
    public mutating func tick(at now: Double) -> Bool { expireMemoryHold(at: now) }

    private mutating func expireMemoryHold(at now: Double) -> Bool {
        guard let until = memoryHeldUntil, now >= until else { return false }
        let before = level
        memoryHeldUntil = nil
        guard level != before else { return false }
        changed(from: before, reason: .conditionsEased, at: now)
        return true
    }

    private mutating func changed(from before: Int, reason: Reason, at now: Double) {
        guard level != before else { return }
        self.reason = reason
        changedAt = now
        struggling = 0
        calm = 0
        settleUntil = now + settings.settle
    }
}

/// How much memory the engine's in-memory caches may take on a device, in bytes. iPadOS ends an app that takes
/// much more than about half the device's memory, and video decoding, the player and the compositor's own buffers
/// need most of that, so the caches together stay near an eighth of it.
public struct CacheBudget: Equatable, Sendable {
    /// Decoded still pictures for the compositor.
    public var stills: Int
    /// Decoded frames of animated pictures (GIFs…).
    public var animatedFrames: Int
    /// Drawn titles and captions.
    public var titles: Int
    /// Drawn graphics (shapes, lower thirds…).
    public var graphics: Int
    /// Timeline thumbnails.
    public var thumbnails: Int
    /// Sound read for analysis (beats, sync, silence).
    public var analysisAudio: Int

    public init(stills: Int, animatedFrames: Int, titles: Int, graphics: Int, thumbnails: Int, analysisAudio: Int) {
        self.stills = stills
        self.animatedFrames = animatedFrames
        self.titles = titles
        self.graphics = graphics
        self.thumbnails = thumbnails
        self.analysisAudio = analysisAudio
    }

    public var total: Int { stills + animatedFrames + titles + graphics + thumbnails + analysisAudio }

    /// The budget for a device with this much memory (`ProcessInfo.physicalMemory`).
    public static func forDevice(physicalMemory: UInt64) -> CacheBudget {
        let mb = 1 << 20
        // Below 2 GB counts as 2 GB, above 16 GB as 16 GB: the shares were chosen for 3–16 GB devices.
        let memory = Int(min(max(physicalMemory, 2 << 30), 16 << 30))
        func share(_ divisor: Int, least: Int, most: Int) -> Int { min(most * mb, max(least * mb, memory / divisor)) }
        return CacheBudget(stills: share(24, least: 64, most: 384),
                           animatedFrames: share(48, least: 32, most: 192),
                           titles: share(64, least: 32, most: 128),
                           graphics: share(96, least: 24, most: 96),
                           thumbnails: share(96, least: 24, most: 96),
                           analysisAudio: share(48, least: 48, most: 192))
    }
}
