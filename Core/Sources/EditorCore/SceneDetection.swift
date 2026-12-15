import Foundation

// Scene edit detection (Premiere's "Scene Edit Detection"): finds the cuts between shots inside one media file, so
// a clip of a finished video (a stream, a download, a camera's single file) can be split into its shots, marked at
// them, or browsed shot by shot.
//
// The app reads the file's frames small (App/Sources/Engine/Analysis/SceneAnalysis.swift) and gives each one's
// colour make-up here, as a histogram, to `SceneSignalBuilder`. That turns them into a `SceneSignal`: per frame,
// how much the picture changed from the frame before (`difference`), and whether the picture before it comes back
// soon after (`flash`, for camera flashes, muzzle flashes and one-frame glitches, which are not cuts). The signal is
// kept per media file, so choosing another sensitivity needs no new reading: `SceneSignal.cuts(_:)` decides.
//
// Deciding (`cuts`): a frame is a cut when its change is
// - at least a floor that falls as the sensitivity rises,
// - larger than the frames either side of it (one cut, not two, for a change spread over two frames),
// - well above the changes around it (about a second each side): more than their mean by several of their standard
//   deviations, and several times their mean, so a moving camera or busy action raises the bar where it happens,
// - not a flash (with `suppressFlashes`): the picture from before it doesn't come back within `flashWindow`.
// Then cuts closer together than `minimumShot` keep only the strongest, and none comes closer than that to the
// start or end of the range asked about.

/// How the cuts are chosen from a signal.
public struct SceneDetectionSettings: Hashable, Codable, Sendable {
    /// 0 only the clearest cuts … 1 every likely one. 0.5 suits most footage.
    public var sensitivity: Double
    /// No shot shorter than this (cuts closer together keep the strongest).
    public var minimumShot: Time
    /// Camera flashes and one-frame glitches are not cuts.
    public var suppressFlashes: Bool

    public static let standard = SceneDetectionSettings()
    public static let minimumShotRange: ClosedRange<Double> = 0...10   // seconds

    public init(sensitivity: Double = 0.5, minimumShot: Time = Time(seconds: 0.5), suppressFlashes: Bool = true) {
        self.sensitivity = sensitivity; self.minimumShot = minimumShot; self.suppressFlashes = suppressFlashes
    }

    /// Numbers inside their ranges.
    public var clamped: SceneDetectionSettings {
        var s = self
        s.sensitivity = sensitivity.isFinite ? min(max(sensitivity, 0), 1) : 0.5
        s.minimumShot = min(max(minimumShot, .zero), Time(seconds: SceneDetectionSettings.minimumShotRange.upperBound))
        return s
    }
}

/// A cut between two shots: the media time of the new shot's first frame, and how big the change was (0…1).
public struct SceneCut: Hashable, Codable, Sendable {
    public var time: Time
    public var strength: Double

    public init(time: Time, strength: Double) { self.time = time; self.strength = strength }
}

/// Per frame of a stretch of a media file: how much the picture changed from the frame before, and how close the
/// picture before it comes back soon after. Made by `SceneSignalBuilder`, saved by the app per media file.
public struct SceneSignal: Hashable, Codable, Sendable {
    public static let currentFormat = 1

    public var format: Int
    public var mediaID: UUID
    /// The stretch of the media read.
    public var range: TimeRange
    /// How far ahead (and back) a flash is looked for.
    public var flashWindow: Time
    /// Each frame's media time, in order.
    public var times: [Time]
    /// Change from the frame before, 0 (the same) … 1 (nothing alike). 0 for the first frame.
    public var difference: [Float]
    /// The smallest change between the picture just before this frame and one within `flashWindow` after it (or
    /// between this frame and one within `flashWindow` before the frame before it). Low: the picture came back, so a
    /// change here is a flash. 1 where nothing was there to compare.
    public var flash: [Float]

    public init(mediaID: UUID, range: TimeRange, flashWindow: Time, times: [Time], difference: [Float], flash: [Float]) {
        format = SceneSignal.currentFormat
        self.mediaID = mediaID; self.range = range; self.flashWindow = flashWindow
        self.times = times; self.difference = difference; self.flash = flash
    }

    public var count: Int { times.count }

    /// Whether it was read over all of a stretch of the media.
    public func covers(_ wanted: TimeRange) -> Bool {
        range.start <= wanted.start && range.end >= wanted.end
    }

    /// The cuts in a stretch of the media (all that was read when nil), in time order.
    public func cuts(_ settings: SceneDetectionSettings = .standard, in wanted: TimeRange? = nil) -> [SceneCut] {
        let s = settings.clamped
        let n = min(times.count, difference.count, flash.count)
        guard n > 1 else { return [] }
        let floor = 0.5 - 0.38 * s.sensitivity          // 0.5 … 0.12
        let deviations = 7 - 4 * s.sensitivity          // 7 … 3
        let ratio = 4 - 2.2 * s.sensitivity             // 4 … 1.8
        // About a second each side, at whatever rate the frames were read.
        let span = max(Double(times[n - 1].flicks - times[0].flicks), 1)
        let perSecond = Double(n - 1) / (span / Double(Time.perSecond))
        let reach = max(4, Int((perSecond * 1).rounded()))
        let window = wanted ?? range
        var candidates: [SceneCut] = []
        for i in 1..<n {
            let d = Double(difference[i])
            guard d >= floor, window.contains(times[i]) || times[i] == window.start else { continue }
            // Bigger than the change of the frames either side (the earlier one wins a tie).
            var peak = true
            for j in max(1, i - 1)...min(n - 1, i + 1) where j != i {
                let o = Double(difference[j])
                if o > d || (o == d && j < i) { peak = false; break }
            }
            guard peak else { continue }
            // Against the changes around it, leaving out its own and its two neighbours'.
            var sum = 0.0, squares = 0.0, count = 0.0
            for j in max(1, i - reach)...min(n - 1, i + reach) where abs(j - i) > 1 {
                let o = Double(difference[j])
                sum += o; squares += o * o; count += 1
            }
            if count > 0 {
                let mean = sum / count
                let sd = sqrt(max(0, squares / count - mean * mean))
                guard d >= mean + deviations * max(sd, 0.01), d >= ratio * mean else { continue }
            }
            if s.suppressFlashes, Double(flash[i]) < 0.5 * d { continue }
            candidates.append(SceneCut(time: times[i], strength: d))
        }
        // The strongest first; one too close to a stronger one, or to the ends, goes.
        var kept: [SceneCut] = []
        let gap = s.minimumShot
        for c in candidates.sorted(by: { $0.strength != $1.strength ? $0.strength > $1.strength : $0.time < $1.time }) {
            guard c.time - window.start >= max(gap, Time(flicks: 1)), window.end - c.time >= max(gap, Time(flicks: 1)) else { continue }
            guard !kept.contains(where: { abs(($0.time - c.time).flicks) < gap.flicks }) else { continue }
            kept.append(c)
        }
        return kept.sorted { $0.time < $1.time }
    }

    /// The shots between the cuts, covering the stretch asked about (all that was read when nil).
    public func shots(_ settings: SceneDetectionSettings = .standard, in wanted: TimeRange? = nil) -> [TimeRange] {
        let window = wanted ?? range
        guard window.duration > .zero else { return [] }
        var edges = [window.start] + cuts(settings, in: window).map(\.time) + [window.end]
        edges = edges.sorted()
        return zip(edges, edges.dropFirst()).compactMap { $0 < $1 ? TimeRange(start: $0, end: $1) : nil }
    }

    /// How alike two histograms are not: half the sum of the differences of their shares, 0 … 1. Histograms of
    /// different lengths, or with nothing in them, count as nothing alike.
    public static func distance(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        var total: Float = 0
        for i in a.indices { total += abs(a[i] - b[i]) }
        return min(1, total / 2)
    }

    /// The histogram as shares adding up to 1 (empty when it holds nothing).
    public static func normalized(_ h: [Float]) -> [Float] {
        var sum: Float = 0
        for v in h where v.isFinite && v > 0 { sum += v }
        guard sum > 0 else { return [] }
        return h.map { $0.isFinite && $0 > 0 ? $0 / sum : 0 }
    }
}

/// Turns frames read in time order (each one's colour histogram) into a `SceneSignal`, holding only the frames of
/// the last `flashWindow`. Feed it from the reading thread; nothing in it is shared.
public struct SceneSignalBuilder: Sendable {
    private let mediaID: UUID
    private let range: TimeRange
    private let flashWindow: Time
    private var times: [Time] = []
    private var difference: [Float] = []
    private var flash: [Float] = []
    /// The latest frames: those within `flashWindow` of the newest, and one more before them.
    private var recent: [(index: Int, time: Time, histogram: [Float])] = []

    public init(mediaID: UUID, range: TimeRange, flashWindow: Time = Time(seconds: 0.3)) {
        self.mediaID = mediaID; self.range = range; self.flashWindow = max(flashWindow, .zero)
    }

    public var frameCount: Int { times.count }

    /// The next frame. One that isn't later than the last is ignored.
    public mutating func add(time: Time, histogram: [Float]) {
        if let last = times.last, time <= last { return }
        let h = SceneSignal.normalized(histogram)
        let j = times.count
        times.append(time)
        difference.append(recent.last.map { SceneSignal.distance($0.histogram, h) } ?? 0)
        // Back: does this picture match one from shortly before the frame before it?
        var back: Float = 1
        for r in recent where r.index <= j - 2 && time - r.time <= flashWindow {
            back = min(back, SceneSignal.distance(r.histogram, h))
        }
        flash.append(back)
        // Ahead, for the frames before: does the picture from before each come back here?
        for (k, r) in recent.enumerated() where k > 0 {
            let i = r.index
            guard i <= j - 1, time - r.time <= flashWindow, recent[k - 1].index == i - 1 else { continue }
            flash[i] = min(flash[i], SceneSignal.distance(recent[k - 1].histogram, h))
        }
        recent.append((j, time, h))
        while recent.count > 2, time - recent[1].time > flashWindow { recent.removeFirst() }
    }

    public func finish() -> SceneSignal {
        SceneSignal(mediaID: mediaID, range: range, flashWindow: flashWindow, times: times, difference: difference,
                    flash: flash)
    }
}

// MARK: - Using the cuts on the timeline

extension Project {
    /// Where cuts in a clip's media (media times, e.g. `SceneCut.time`) fall on the timeline inside the clip: on
    /// frames, at least a frame from its ends and from each other, in time order. None for a freeze frame or a
    /// clip without media of its own length.
    public func sceneCutTimes(in clipID: UUID, cuts: [Time]) -> [Time] {
        guard let clip = clip(clipID), !clip.freeze, sourceLength(of: clip) != nil else { return [] }
        let range = clip.sourceRange
        var out: [Time] = []
        for cut in cuts where cut > range.start && cut < range.end {
            let t = settings.frameRate.snap(clip.timelineTime(atSource: cut))
            guard t - clip.start >= frame, clip.end - t >= frame else { continue }
            out.append(t)
        }
        out.sort()
        var kept: [Time] = []
        for t in out where kept.last.map({ t - $0 >= frame }) ?? true { kept.append(t) }
        return kept
    }

    /// Cuts a clip (and its linked clips) at every cut in its media (`sceneCutTimes`). Gives the ids of its pieces
    /// in time order; the first keeps the clip's id. `outOfRange` when no cut falls inside it. One edit.
    @discardableResult
    public mutating func splitAtSceneCuts(_ clipID: UUID, cuts: [Time]) throws -> [UUID] {
        _ = try unlockedGroup(clipID)
        let times = sceneCutTimes(in: clipID, cuts: cuts)
        guard !times.isEmpty else { throw EditError.outOfRange }
        return try transact { p in
            var rights: [UUID] = []
            // Latest first, so the clip keeps its id as the left piece each time.
            for t in times.reversed() { rights.append(try p.split(clipID, at: t).right) }
            return [clipID] + rights.reversed()
        }
    }

    /// A timeline marker at every cut in a clip's media (`sceneCutTimes`), named "Scene 2", "Scene 3"… (the clip's
    /// first shot is scene 1). A time that already has a marker gets none. Gives the markers added.
    @discardableResult
    public mutating func addSceneMarkers(for clipID: UUID, cuts: [Time], color: MarkerColor = .orange) throws -> [Marker] {
        guard clip(clipID) != nil else { throw EditError.noSuchClip }
        var added: [Marker] = []
        for (n, t) in sceneCutTimes(in: clipID, cuts: cuts).enumerated() where !markers.contains(where: { $0.time == t }) {
            added.append(addMarker(at: t, name: "Scene \(n + 2)", color: color))
        }
        return added
    }
}
