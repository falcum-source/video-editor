import Foundation

// Stabilisation (like Premiere's Warp Stabilizer): the app reads a clip's frames and measures how the picture moves
// from each frame to the next (`MotionAnalysis`, kept in a file of its own next to the project). Here that motion is
// added up into the camera's path, the path is smoothed (or held still), and each frame gets the correction that
// moves it from where the camera was to where the smoothed camera is, plus the zoom that hides the edges the
// correction uncovers. Everything is in the media's own time, so splitting, trimming and speed changes keep working.
//
// Geometry: a picture's points are measured from its centre in PICTURE HEIGHTS (both x and y, so turns stay round),
// y pointing down, angles in radians clockwise (on a y-down picture the usual rotation matrix turns clockwise).

// MARK: - Poses

/// A move, turn and resize of a picture about its centre: p' = scale · R(angle) · p + (x, y), in picture heights
/// from the centre (y down), the angle in radians, clockwise.
public struct CameraPose: Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double
    public var angle: Double
    /// The natural log of the scale, so poses can be averaged and smoothed.
    public var logScale: Double

    public init(x: Double = 0, y: Double = 0, angle: Double = 0, logScale: Double = 0) {
        self.x = x; self.y = y; self.angle = angle; self.logScale = logScale
    }
    public static let identity = CameraPose()

    public var scale: Double { exp(logScale) }

    public func apply(_ px: Double, _ py: Double) -> (x: Double, y: Double) {
        let s = scale, c = cos(angle), n = sin(angle)
        return (s * (c * px - n * py) + x, s * (n * px + c * py) + y)
    }

    /// `self` done after `first`: p ↦ self(first(p)).
    public func composed(after first: CameraPose) -> CameraPose {
        let moved = CameraPose(x: 0, y: 0, angle: angle, logScale: logScale).apply(first.x, first.y)
        return CameraPose(x: moved.x + x, y: moved.y + y, angle: angle + first.angle, logScale: logScale + first.logScale)
    }

    public var inverse: CameraPose {
        let back = CameraPose(x: 0, y: 0, angle: -angle, logScale: -logScale).apply(-x, -y)
        return CameraPose(x: back.x, y: back.y, angle: -angle, logScale: -logScale)
    }

    /// Each number moved `share` of the way to `other`'s.
    public func interpolated(to other: CameraPose, _ share: Double) -> CameraPose {
        CameraPose(x: x + (other.x - x) * share, y: y + (other.y - y) * share,
                   angle: angle + (other.angle - angle) * share, logScale: logScale + (other.logScale - logScale) * share)
    }

    var isFinite: Bool { x.isFinite && y.isFinite && angle.isFinite && logScale.isFinite }

    /// The move, turn and resize that best takes `from` points to `to` points (least squares). nil for fewer than
    /// two distinct points.
    public static func fit(from: [(x: Double, y: Double)], to: [(x: Double, y: Double)]) -> CameraPose? {
        let n = min(from.count, to.count)
        guard n >= 2 else { return nil }
        var mx = 0.0, my = 0.0, nx = 0.0, ny = 0.0
        for i in 0..<n { mx += from[i].x; my += from[i].y; nx += to[i].x; ny += to[i].y }
        mx /= Double(n); my /= Double(n); nx /= Double(n); ny /= Double(n)
        // As complex numbers: to = c · from + d, c = Σ (to − m')·conj(from − m) / Σ |from − m|².
        var re = 0.0, im = 0.0, norm = 0.0
        for i in 0..<n {
            let ax = from[i].x - mx, ay = from[i].y - my
            let bx = to[i].x - nx, by = to[i].y - ny
            re += bx * ax + by * ay
            im += by * ax - bx * ay
            norm += ax * ax + ay * ay
        }
        guard norm > 1e-12 else { return nil }
        re /= norm; im /= norm
        let size = hypot(re, im)
        guard size > 1e-9 else { return nil }
        let pose = CameraPose(x: 0, y: 0, angle: atan2(im, re), logScale: log(size))
        let m = pose.apply(mx, my)
        return CameraPose(x: nx - m.x, y: ny - m.y, angle: pose.angle, logScale: pose.logScale)
    }

    /// The same change for Core Image (pixels, y up) as a CGAffineTransform's a, b, c, d, tx, ty, for a picture
    /// whose centre is at `midX`, `midY` and that is `height` pixels high.
    public func pixelAffine(midX: Double, midY: Double, height: Double)
        -> (a: Double, b: Double, c: Double, d: Double, tx: Double, ty: Double) {
        let s = scale, co = cos(angle), si = sin(angle)
        // Flipping y on both sides of the change: [[s·cos, s·sin], [−s·sin, s·cos]].
        let a = s * co, c = s * si, b = -s * si, d = s * co
        let tx = midX - (a * midX + c * midY) + height * x
        let ty = midY - (b * midX + d * midY) - height * y
        return (a, b, c, d, tx, ty)
    }
}

// MARK: - Analysis (kept in a file of its own)

/// How the picture of a stretch of a media file moves from frame to frame, as measured by the app. Saved in the
/// project's Analysis folder as `<id>.motion` (`encoded()`), not in the project file: it can be long.
public struct MotionAnalysis: Identifiable, Hashable, Sendable {
    public static let fileFormat = 1

    public var id: UUID
    public var mediaID: UUID
    /// The part of the media file that was read, in its own time.
    public var sourceRange: TimeRange
    /// The upright picture's width over its height.
    public var aspect: Double
    /// The media time of each frame read, rising.
    public var times: [Time]
    /// How the picture moved from the frame before to each frame (the first is `.identity`), in picture heights.
    public var steps: [CameraPose]

    public init(id: UUID = UUID(), mediaID: UUID, sourceRange: TimeRange, aspect: Double, times: [Time],
                steps: [CameraPose]) {
        self.id = id; self.mediaID = mediaID; self.sourceRange = sourceRange; self.aspect = aspect
        self.times = times; self.steps = steps
    }

    /// Where the camera was at each frame, against the first frame (the steps added up).
    public var path: [CameraPose] {
        var out: [CameraPose] = []
        out.reserveCapacity(steps.count)
        var pose = CameraPose.identity
        for (i, step) in steps.enumerated() {
            if i > 0, step.isFinite { pose = step.composed(after: pose) }
            out.append(pose)
        }
        return out
    }

    /// Whether it was made from the same file and covers a stretch of it (to within a frame).
    public func covers(mediaID: UUID, _ range: TimeRange, slack: Time = Time(seconds: 0.05)) -> Bool {
        mediaID == self.mediaID && range.start + slack >= sourceRange.start && range.end <= sourceRange.end + slack
    }

    /// The file's bytes: JSON, with the times and steps packed as little-endian numbers.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(File(self))
    }

    public static func decode(_ data: Data) throws -> MotionAnalysis {
        try JSONDecoder().decode(File.self, from: data).analysis()
    }

    public enum Failure: Error, Equatable { case newerFormat(Int), damaged }

    /// The saved form.
    private struct File: Codable {
        var format: Int
        var id: UUID
        var mediaID: UUID
        var sourceRange: TimeRange
        var aspect: Double
        /// Int64 flicks each.
        var times: Data
        /// Four Float32 each: x, y, angle, logScale.
        var steps: Data

        init(_ a: MotionAnalysis) {
            format = MotionAnalysis.fileFormat
            id = a.id; mediaID = a.mediaID; sourceRange = a.sourceRange; aspect = a.aspect
            var t = Data(capacity: a.times.count * 8)
            for time in a.times { withUnsafeBytes(of: time.flicks.littleEndian) { t.append(contentsOf: $0) } }
            times = t
            var s = Data(capacity: a.steps.count * 16)
            for step in a.steps {
                for v in [step.x, step.y, step.angle, step.logScale] {
                    withUnsafeBytes(of: Float(v).bitPattern.littleEndian) { s.append(contentsOf: $0) }
                }
            }
            steps = s
        }

        func analysis() throws -> MotionAnalysis {
            guard format <= MotionAnalysis.fileFormat else { throw Failure.newerFormat(format) }
            guard times.count % 8 == 0, steps.count % 16 == 0, times.count / 8 == steps.count / 16 else {
                throw Failure.damaged
            }
            let t = [UInt8](times), s = [UInt8](steps)
            func u64(_ at: Int) -> UInt64 { (0..<8).reduce(UInt64(0)) { $0 | UInt64(t[at + $1]) << (8 * UInt64($1)) } }
            func f32(_ at: Int) -> Double {
                Double(Float(bitPattern: (0..<4).reduce(UInt32(0)) { $0 | UInt32(s[at + $1]) << (8 * UInt32($1)) }))
            }
            let count = t.count / 8
            var out = MotionAnalysis(id: id, mediaID: mediaID, sourceRange: sourceRange, aspect: aspect, times: [], steps: [])
            out.times.reserveCapacity(count); out.steps.reserveCapacity(count)
            for i in 0..<count {
                out.times.append(Time(flicks: Int64(bitPattern: u64(i * 8))))
                out.steps.append(CameraPose(x: f32(i * 16), y: f32(i * 16 + 4), angle: f32(i * 16 + 8), logScale: f32(i * 16 + 12)))
            }
            guard zip(out.times, out.times.dropFirst()).allSatisfy({ $0 < $1 }) else { throw Failure.damaged }
            return out
        }
    }
}

// MARK: - The clip's setting

public enum StabilizationMode: String, Codable, CaseIterable, Sendable {
    /// The camera's path smoothed by `smoothness`: shake goes, pans stay.
    case smooth
    /// The camera held still, as on a tripod (as far as the zoom limit allows).
    case noMotion

    public var title: String {
        switch self {
        case .smooth: return "Smooth motion"
        case .noMotion: return "No motion"
        }
    }
}

/// A clip's stabilisation. The measured motion is in the file `analysisID` names (`MotionAnalysis`); this keeps
/// the choices and the zoom.
public struct Stabilization: Hashable, Codable, Sendable {
    public static let smoothnessRange: ClosedRange<Double> = 0...100
    public static let cropRange: ClosedRange<Double> = 1...4
    public static let maxZoomRange: ClosedRange<Double> = 1...3
    public static let defaultSmoothness = 50.0
    public static let defaultMaxZoom = 1.5

    /// The analysis file's id.
    public var analysisID: UUID
    /// The clip it was made for (a split's halves share it: the analysis is in media time).
    public var clipID: UUID
    /// The part of the media the analysis covers, in its own time.
    public var sourceRange: TimeRange
    public var mode: StabilizationMode
    /// 0 (none) … 100 (smoothest), for `.smooth`.
    public var smoothness: Double
    /// The zoom is worked out from the analysis (whenever the settings change), no larger than `maxZoom`.
    public var autoScale: Bool
    /// The zoom around the picture's centre that hides the edges the correction uncovers, 1 … 4.
    public var crop: Double
    /// The most `autoScale` may zoom; where steadier would need more, the correction is eased off instead.
    public var maxZoom: Double

    public init(analysisID: UUID, clipID: UUID, sourceRange: TimeRange, mode: StabilizationMode = .smooth,
                smoothness: Double = Stabilization.defaultSmoothness, autoScale: Bool = true, crop: Double = 1,
                maxZoom: Double = Stabilization.defaultMaxZoom) {
        self.analysisID = analysisID; self.clipID = clipID; self.sourceRange = sourceRange; self.mode = mode
        self.smoothness = smoothness; self.autoScale = autoScale; self.crop = crop; self.maxZoom = maxZoom
    }

    /// Every number finite and inside its range.
    public var clamped: Stabilization {
        var s = self
        func c(_ v: Double, _ r: ClosedRange<Double>, _ d: Double) -> Double { v.isFinite ? min(max(v, r.lowerBound), r.upperBound) : d }
        s.smoothness = c(smoothness, Stabilization.smoothnessRange, Stabilization.defaultSmoothness)
        s.crop = c(crop, Stabilization.cropRange, 1)
        s.maxZoom = c(maxZoom, Stabilization.maxZoomRange, Stabilization.defaultMaxZoom)
        return s
    }

    var isSound: Bool { self == clamped }
}

// MARK: - Solving

/// The correction of each analysed frame.
public struct StabilizationSolution: Sendable {
    public let times: [Time]
    /// Per frame, before the zoom: what moves the frame from where the camera was to where it should be.
    public let corrections: [CameraPose]
    /// The zoom needed to hide the edges of every corrected frame (at most the zoom limit asked for).
    public let zoom: Double
    /// Even at `zoom` some frames would show an edge (the correction couldn't be eased off enough).
    public let edgesShow: Bool
    public let aspect: Double

    /// The correction at a media time: in between frames by straight lines, the first or last frame's outside.
    public func correction(at sourceTime: Time) -> CameraPose {
        guard let first = times.first, let last = times.last else { return .identity }
        if sourceTime <= first { return corrections[0] }
        if sourceTime >= last { return corrections[corrections.count - 1] }
        var low = 0, high = times.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if times[mid] <= sourceTime { low = mid } else { high = mid - 1 }
        }
        let a = times[low], b = times[low + 1]
        let f = Double((sourceTime - a).flicks) / Double(max(1, (b - a).flicks))
        return corrections[low].interpolated(to: corrections[low + 1], f)
    }

    /// The whole change of the picture at a media time: the correction, then `zoom` about the centre.
    public func warp(at sourceTime: Time, zoom: Double) -> CameraPose {
        CameraPose(logScale: log(max(zoom, 1e-6))).composed(after: correction(at: sourceTime))
    }

    /// A box of the unstabilised picture where it is in the stabilised one (the zoom included).
    public func stabilized(_ box: PictureBox, at sourceTime: Time, zoom: Double) -> PictureBox {
        box.mapped(by: warp(at: sourceTime, zoom: zoom), aspect: aspect)
    }

    /// A box of the stabilised picture where it is in the unstabilised one.
    public func unstabilized(_ box: PictureBox, at sourceTime: Time, zoom: Double) -> PictureBox {
        box.mapped(by: warp(at: sourceTime, zoom: zoom).inverse, aspect: aspect)
    }
}

public enum Stabilizer {
    /// How long (seconds) the smoothing reaches at smoothness 100 (one standard deviation).
    public static let longestSmoothing = 2.0

    /// The smoothing's standard deviation in frames for a smoothness and frame length.
    public static func sigmaFrames(smoothness: Double, frameSeconds: Double) -> Double {
        guard frameSeconds > 0, smoothness > 0 else { return 0 }
        return min(smoothness, 100) / 100 * longestSmoothing / frameSeconds
    }

    /// Values smoothed with a Gaussian of `sigma` samples. The ends are mirrored through the end value, so a steady
    /// pan stays exactly as it is up to the last frame.
    public static func smooth(_ values: [Double], sigma: Double) -> [Double] {
        let n = values.count
        guard sigma > 0.01, n > 2 else { return values }
        let reach = max(1, Int((3 * sigma).rounded(.up)))
        var weights = [Double](repeating: 0, count: reach + 1)
        for k in 0...reach { weights[k] = exp(-Double(k * k) / (2 * sigma * sigma)) }
        func at(_ j: Int) -> Double {
            if j < 0 {
                let m = min(-j, n - 1)
                return 2 * values[0] - values[m]
            }
            if j >= n {
                let m = max(2 * (n - 1) - j, 0)
                return 2 * values[n - 1] - values[m]
            }
            return values[j]
        }
        var out = [Double](repeating: 0, count: n)
        for i in 0..<n {
            var sum = values[i] * weights[0], total = weights[0]
            for k in 1...reach {
                sum += (at(i - k) + at(i + k)) * weights[k]
                total += 2 * weights[k]
            }
            out[i] = sum / total
        }
        return out
    }

    /// A camera path smoothed number by number.
    public static func smooth(_ path: [CameraPose], sigma: Double) -> [CameraPose] {
        let x = smooth(path.map(\.x), sigma: sigma), y = smooth(path.map(\.y), sigma: sigma)
        let a = smooth(path.map(\.angle), sigma: sigma), s = smooth(path.map(\.logScale), sigma: sigma)
        return path.indices.map { CameraPose(x: x[$0], y: y[$0], angle: a[$0], logScale: s[$0]) }
    }

    /// The zoom about the centre (≥ 1) that keeps the whole frame covered once `correction` is applied to a
    /// picture `aspect` wide and 1 high; `.infinity` when no zoom can (it was moved further than half the frame).
    public static func requiredZoom(for correction: CameraPose, aspect: Double) -> Double {
        // Each corner c of the frame, shrunk by k = 1/zoom, must come from inside the picture:
        // |(A⁻¹c)·k − A⁻¹b| ≤ half the picture, along x and along y. The largest such k ≤ 1 is the answer.
        let back = correction.inverse
        let turn = CameraPose(angle: back.angle, logScale: back.logScale)
        // The corrected-away point of a frame point q is turn(q) + w.
        let w = (x: back.x, y: back.y)
        let halves = (x: aspect / 2, y: 0.5)
        var upper = 1.0, lower = 0.0
        for corner in [(-halves.x, -halves.y), (halves.x, -halves.y), (-halves.x, halves.y), (halves.x, halves.y)] {
            let u = turn.apply(corner.0, corner.1)
            // The source point is u·k + w; it must lie within ±h.
            for (uc, wc, h) in [(u.x, w.x, halves.x), (u.y, w.y, halves.y)] {
                if abs(uc) < 1e-12 {
                    if abs(wc) > h + 1e-12 { return .infinity }
                    continue
                }
                let k1 = (-h - wc) / uc, k2 = (h - wc) / uc
                upper = min(upper, max(k1, k2))
                lower = max(lower, min(k1, k2))
            }
        }
        guard upper > 1e-9, upper >= lower - 1e-12 else { return .infinity }
        return 1 / upper
    }

    /// Each frame's correction and the zoom for an analysis and a clip's choices.
    public static func solve(_ analysis: MotionAnalysis, mode: StabilizationMode, smoothness: Double,
                             maxZoom: Double) -> StabilizationSolution {
        let path = analysis.path
        let aspect = analysis.aspect > 0 && analysis.aspect.isFinite ? analysis.aspect : 16.0 / 9
        guard !path.isEmpty else {
            return StabilizationSolution(times: analysis.times, corrections: [], zoom: 1, edgesShow: false, aspect: aspect)
        }
        let target: [CameraPose]
        switch mode {
        case .smooth:
            target = smooth(path, sigma: sigmaFrames(smoothness: smoothness, frameSeconds: frameSeconds(analysis.times)))
        case .noMotion:
            // Held at the camera's average place: the least zoom on the whole.
            let n = Double(path.count)
            let mean = CameraPose(x: path.map(\.x).reduce(0, +) / n, y: path.map(\.y).reduce(0, +) / n,
                                  angle: path.map(\.angle).reduce(0, +) / n, logScale: path.map(\.logScale).reduce(0, +) / n)
            target = Array(repeating: mean, count: path.count)
        }
        let limit = max(1, maxZoom.isFinite ? maxZoom : defaultLimit)
        func correction(_ i: Int, _ share: Double) -> CameraPose {
            path[i].interpolated(to: target[i], share).composed(after: path[i].inverse)
        }
        // How much of each frame's correction fits inside the zoom limit (1 all of it).
        var shares = [Double](repeating: 1, count: path.count)
        for i in path.indices where requiredZoom(for: correction(i, 1), aspect: aspect) > limit {
            var low = 0.0, high = 1.0
            for _ in 0..<24 {
                let mid = (low + high) / 2
                if requiredZoom(for: correction(i, mid), aspect: aspect) <= limit { low = mid } else { high = mid }
            }
            shares[i] = low
        }
        // Eased in and out over nearby frames, never above what a frame allows: the smallest share within reach,
        // then averaged over the same reach (each average only takes minimums that include the frame's own).
        if shares.contains(where: { $0 < 1 }) {
            let reach = max(1, Int((sigmaFrames(smoothness: max(smoothness, 25), frameSeconds: frameSeconds(analysis.times)) / 2).rounded()))
            let n = shares.count
            let lowest = (0..<n).map { i in shares[max(0, i - reach)...min(n - 1, i + reach)].min() ?? 1 }
            shares = (0..<n).map { i in
                let window = lowest[max(0, i - reach)...min(n - 1, i + reach)]
                return window.reduce(0, +) / Double(window.count)
            }
        }
        let corrections = path.indices.map { correction($0, shares[$0]) }
        let needed = corrections.map { requiredZoom(for: $0, aspect: aspect) }.max() ?? 1
        return StabilizationSolution(times: analysis.times, corrections: corrections, zoom: min(needed, limit),
                                     edgesShow: needed > limit + 1e-6, aspect: aspect)
    }

    static let defaultLimit = Stabilization.defaultMaxZoom

    /// The usual length of a frame in seconds (the median gap), 1/30 when unknown.
    static func frameSeconds(_ times: [Time]) -> Double {
        let gaps = zip(times, times.dropFirst()).map { ($1 - $0).seconds }.filter { $0 > 0 }.sorted()
        return gaps.isEmpty ? 1.0 / 30 : gaps[gaps.count / 2]
    }
}

// MARK: - Edits

extension Clip {
    /// A media time of the clip as a timeline time (the inverse of `sourceTime(at:)`).
    public func timelineTime(atSource sourceTime: Time) -> Time {
        start + (sourceTime - sourceStart).scaled(by: speed > 0 ? 1 / speed : 1)
    }
}

extension Project {
    /// Sets or (nil) removes a clip's stabilisation. Only for video clips on a video track; numbers are kept inside
    /// their ranges. Only this clip: a linked sound clip has no picture.
    public mutating func setStabilization(_ stabilization: Stabilization?, of clipID: UUID) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard tracks[at.track].kind == .video,
              mediaItem(tracks[at.track].clips[at.clip].mediaID)?.kind == .video else { throw EditError.wrongTrackKind }
        tracks[at.track].clips[at.clip].stabilization = stabilization?.clamped
    }

    /// Whether a stabilised clip now plays media its analysis doesn't cover (it was trimmed longer): the screens
    /// can offer to analyse it again. False for clips without stabilisation.
    public func stabilizationNeedsAnalysis(_ clipID: UUID) -> Bool {
        guard let clip = clip(clipID), let s = clip.stabilization else { return false }
        let slack = frame
        return clip.sourceStart + slack < s.sourceRange.start || clip.sourceRange.end > s.sourceRange.end + slack
    }

    /// What is wrong with a clip's stabilisation and tracking masks, for `problems()`.
    func analysisProblems(_ clip: Clip, on track: Track) -> [String] {
        var out: [String] = []
        if let s = clip.stabilization {
            if track.kind != .video || mediaItem(clip.mediaID)?.kind != .video {
                out.append("stabilisation on a clip without video on \(track.name)")
            }
            if !s.isSound { out.append("stabilisation numbers out of range on \(track.name)") }
        }
        for mask in clip.masks where !mask.amount.isFinite || !Mask.amountRange.contains(mask.amount) {
            out.append("mask amount out of range on \(track.name)")
        }
        return out
    }
}
