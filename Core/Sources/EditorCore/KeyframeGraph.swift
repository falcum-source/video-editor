import Foundation

// Premiere-style keyframe interpolation: what the value graph is made of.
//
// Temporal (in time): each keyframe has an incoming and an outgoing side, each linear or Bézier (the outgoing one may
// also hold), with a handle per side: its speed (the slope of the value graph there, value units per second of the
// clip's source time) and influence (how far into the stretch on that side it reaches, 0…1 of the stretch's time),
// as in After Effects' keyframe velocity. A stretch between two keyframes is the cubic Bézier in (time, value) through
// the two keyframes and those two handles; it is solved for its parameter at a time like the easing curves, and
// never runs back in time (influences inside 0…1). How the handles move together: broken (each on its own),
// continuous (one speed through the keyframe) or auto (worked out from the neighbours, smooth without overshooting).
//
// Spatial (in the frame): a clip's position can follow a motion path through its keyframes, curved by the tangents
// kept on its Position X keyframes; its timing is then the distance travelled along the path (see `ClipKeyframes`).

// MARK: - Temporal types

/// One side of a keyframe in time.
public enum TemporalSide: String, Codable, Sendable {
    case linear, bezier
    /// Outgoing only: the value stays until the next keyframe.
    case hold

    public init(from decoder: Decoder) throws {
        // A kind from a newer version opens as linear rather than not opening the project.
        self = TemporalSide(rawValue: (try? decoder.singleValueContainer().decode(String.self)) ?? "") ?? .linear
    }
}

/// How a keyframe's two Bézier handles move together.
public enum HandleMode: String, Codable, Sendable {
    /// Each side on its own (Premiere's Bézier with the handles broken).
    case broken
    /// One speed through the keyframe: dragging one handle turns the other (Continuous Bézier).
    case continuous
    /// Worked out from the neighbouring keyframes whenever they change (Auto Bézier). Dragging a handle makes it
    /// continuous.
    case auto

    public init(from decoder: Decoder) throws {
        self = HandleMode(rawValue: (try? decoder.singleValueContainer().decode(String.self)) ?? "") ?? .broken
    }
}

/// A Bézier handle in time, as After Effects' keyframe velocity.
public struct TemporalHandle: Hashable, Codable, Sendable {
    /// The slope of the value graph at the keyframe on this side: value units per second of the clip's source time
    /// (for a motion path: frame heights per second along the path).
    public var speed: Double
    /// How far the handle reaches into the stretch on its side: 0…1 of that stretch's time.
    public var influence: Double

    public static let defaultInfluence = 1.0 / 3

    public init(speed: Double, influence: Double = TemporalHandle.defaultInfluence) {
        self.speed = speed; self.influence = influence
    }

    /// Finite, influence inside 0…1.
    public var clamped: TemporalHandle {
        TemporalHandle(speed: speed.isFinite ? speed : 0,
                       influence: influence.isFinite ? min(max(influence, 0), 1) : TemporalHandle.defaultInfluence)
    }

    private enum CodingKeys: String, CodingKey { case speed, influence }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        speed = (try? c.decodeIfPresent(Double.self, forKey: .speed)) ?? 0
        influence = (try? c.decodeIfPresent(Double.self, forKey: .influence)) ?? TemporalHandle.defaultInfluence
        self = clamped
    }
}

/// A keyframe's interpolation in time: both sides and their handles.
public struct KeyframeTemporal: Hashable, Codable, Sendable {
    /// How the value arrives (linear or Bézier; never hold).
    public var incoming: TemporalSide
    /// How it leaves: linear, Bézier or hold.
    public var outgoing: TemporalSide
    public var mode: HandleMode
    public var inHandle: TemporalHandle
    public var outHandle: TemporalHandle

    public init(incoming: TemporalSide = .linear, outgoing: TemporalSide = .linear, mode: HandleMode = .broken,
                inHandle: TemporalHandle = TemporalHandle(speed: 0), outHandle: TemporalHandle = TemporalHandle(speed: 0)) {
        self.incoming = incoming == .hold ? .linear : incoming
        self.outgoing = outgoing; self.mode = mode
        self.inHandle = inHandle.clamped; self.outHandle = outHandle.clamped
    }

    /// The menu item it matches (Premiere's names), or nil for a mix no item gives (e.g. linear in, Bézier out with
    /// speed).
    public var interpolation: KeyframeInterpolation? {
        if outgoing == .hold { return .hold }
        switch (incoming, outgoing) {
        case (.linear, .linear): return .linear
        case (.bezier, .bezier):
            switch mode {
            case .auto: return .autoBezier
            case .continuous:
                return inHandle.speed == 0 && outHandle.speed == 0 ? .easyEase : .continuousBezier
            case .broken: return .bezier
            }
        case (.bezier, _): return inHandle.speed == 0 ? .easeIn : nil
        case (_, .bezier): return outHandle.speed == 0 ? .easeOut : nil
        default: return nil
        }
    }

    var isSound: Bool { incoming != .hold && inHandle == inHandle.clamped && outHandle == outHandle.clamped }

    private enum CodingKeys: String, CodingKey { case incoming, outgoing, mode, inHandle, outHandle }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(incoming: (try? c.decodeIfPresent(TemporalSide.self, forKey: .incoming)) ?? .linear,
                  outgoing: (try? c.decodeIfPresent(TemporalSide.self, forKey: .outgoing)) ?? .linear,
                  mode: (try? c.decodeIfPresent(HandleMode.self, forKey: .mode)) ?? .broken,
                  inHandle: (try? c.decodeIfPresent(TemporalHandle.self, forKey: .inHandle)) ?? TemporalHandle(speed: 0),
                  outHandle: (try? c.decodeIfPresent(TemporalHandle.self, forKey: .outHandle)) ?? TemporalHandle(speed: 0))
    }
}

/// The keyframe interpolation menu (Premiere's, with After Effects' Easy Ease).
public enum KeyframeInterpolation: String, CaseIterable, Sendable {
    case linear, bezier, autoBezier, continuousBezier, hold, easeIn, easeOut, easyEase

    public var title: String {
        switch self {
        case .linear: return "Linear"
        case .bezier: return "Bezier"
        case .autoBezier: return "Auto Bezier"
        case .continuousBezier: return "Continuous Bezier"
        case .hold: return "Hold"
        case .easeIn: return "Ease In"
        case .easeOut: return "Ease Out"
        case .easyEase: return "Easy Ease"
        }
    }
}

/// Which handle of a keyframe.
public enum KeyframeHandleSide: String, Codable, Sendable { case incoming, outgoing }

// MARK: - A stretch of the value graph

/// The stretch between two keyframes as a cubic Bézier in (time, value): x is the share of the stretch's time
/// (handles inside 0…1, so it never runs back), y the value itself. From the keyframes' handles when both have them,
/// else from the earlier one's easing.
struct CurveSegment {
    let start: Time
    /// The stretch's length in flicks and in seconds.
    let span: Double, seconds: Double
    let hold: Bool
    let v0: Double, c1: Double, c2: Double, v1: Double
    /// The handles' x, 0…1 of the stretch.
    let x1: Double, x2: Double
    private let curve: UnitBezier

    init(_ a: Keyframe, _ b: Keyframe) {
        start = a.time
        span = Double((b.time - a.time).flicks)
        seconds = span / Double(Time.perSecond)
        v0 = a.value; v1 = b.value
        let d = v1 - v0
        if let ta = a.temporal, let tb = b.temporal {
            hold = ta.outgoing == .hold
            if ta.outgoing == .bezier {
                x1 = ta.outHandle.influence; c1 = v0 + ta.outHandle.speed * x1 * seconds
            } else {
                x1 = 1.0 / 3; c1 = v0 + d / 3
            }
            if tb.incoming == .bezier {
                let i = tb.inHandle.influence
                x2 = 1 - i; c2 = v1 - tb.inHandle.speed * i * seconds
            } else {
                x2 = 2.0 / 3; c2 = v1 - d / 3
            }
        } else {
            hold = a.easing == .hold
            let p = a.easing.normalized.controlPoints ?? EasingControlPoints(x1: 1.0 / 3, y1: 0, x2: 2.0 / 3, y2: 1)
            x1 = p.x1; x2 = p.x2; c1 = v0 + p.y1 * d; c2 = v0 + p.y2 * d
        }
        curve = UnitBezier(EasingControlPoints(x1: x1, y1: 0, x2: x2, y2: 1))
    }

    private func parameter(at time: Time) -> Double {
        guard span > 0 else { return 1 }
        let f = min(max(Double((time - start).flicks) / span, 0), 1)
        return curve.t(atX: f)
    }

    private func y(_ t: Double) -> Double {
        let u = 1 - t
        return u * u * u * v0 + 3 * u * u * t * c1 + 3 * u * t * t * c2 + t * t * t * v1
    }

    private func dy(_ t: Double) -> Double {
        let u = 1 - t
        return 3 * u * u * (c1 - v0) + 6 * u * t * (c2 - c1) + 3 * t * t * (v1 - c2)
    }

    func value(at time: Time) -> Double {
        if span <= 0 || Double((time - start).flicks) >= span { return v1 }
        if hold { return v0 }
        return y(parameter(at: time))
    }

    /// How fast the value changes at a time, per second of source time. 0 in a hold.
    func slope(at time: Time) -> Double {
        guard !hold, seconds > 0 else { return 0 }
        var t = parameter(at: time)
        // Where x stands still (a handle with no influence) the slope is the limit: step a little inside.
        if abs(curve.dx(t)) < 1e-9 { t = t < 0.5 ? min(t + 1e-4, 1) : max(t - 1e-4, 0) }
        let dx = curve.dx(t)
        guard abs(dx) > 1e-12 else { return 0 }
        return dy(t) / dx / seconds
    }
}

extension Keyframe {
    /// How fast a list of keyframes' value changes at a source time, per second of source time: 0 before the first,
    /// after the last and in a hold.
    static func slope(_ keyframes: [Keyframe], at time: Time) -> Double {
        guard keyframes.count >= 2, let first = keyframes.first, let last = keyframes.last,
              time >= first.time, time < last.time else { return 0 }
        let i = segmentIndex(keyframes, at: time)
        return CurveSegment(keyframes[i], keyframes[i + 1]).slope(at: time)
    }
}

// MARK: - Handles on a list of keyframes

extension Array where Element == Keyframe {
    /// Some keyframe has handles: the list was edited in the graph.
    var usesHandles: Bool { contains { $0.temporal != nil } }

    /// Seconds and value change of the stretch from keyframe `i` to the next.
    private func stretch(_ i: Int) -> (seconds: Double, delta: Double)? {
        guard i >= 0, i + 1 < count else { return nil }
        return ((self[i + 1].time - self[i].time).seconds, self[i + 1].value - self[i].value)
    }

    /// The straight slope of the stretch from `i` to the next (0 when there is none).
    func chordSpeed(_ i: Int) -> Double {
        guard let s = stretch(i), s.seconds > 0 else { return 0 }
        return s.delta / s.seconds
    }

    /// The two handles an easing curve over a stretch makes: the earlier keyframe's outgoing side and the later
    /// one's incoming side. Exact (the same curve) but for a handle with no time and some value (x 0 with y not 0),
    /// which has no speed and is flattened.
    static func sides(of easing: Easing, seconds: Double, delta: Double)
        -> (outSide: TemporalSide, out: TemporalHandle, inSide: TemporalSide, in: TemporalHandle) {
        let chord = seconds > 0 ? delta / seconds : 0
        switch easing.normalized {
        case .hold: return (.hold, TemporalHandle(speed: chord), .linear, TemporalHandle(speed: chord))
        case .linear: return (.linear, TemporalHandle(speed: chord), .linear, TemporalHandle(speed: chord))
        case let e:
            let p = e.controlPoints!
            let outSpeed = p.x1 > 0 && seconds > 0 ? p.y1 * delta / (p.x1 * seconds) : 0
            let inSpeed = p.x2 < 1 && seconds > 0 ? (1 - p.y2) * delta / ((1 - p.x2) * seconds) : 0
            return (.bezier, TemporalHandle(speed: outSpeed, influence: p.x1),
                    .bezier, TemporalHandle(speed: inSpeed, influence: 1 - p.x2))
        }
    }

    /// The handles keyframe `i` has without any of its own: from the easing of the stretches on either side.
    func derivedTemporal(_ i: Int) -> KeyframeTemporal {
        var t = KeyframeTemporal()
        if let s = stretch(i - 1) {
            let sides = Self.sides(of: self[i - 1].easing, seconds: s.seconds, delta: s.delta)
            t.incoming = sides.inSide; t.inHandle = sides.in
        }
        if let s = stretch(i) {
            let sides = Self.sides(of: self[i].easing, seconds: s.seconds, delta: s.delta)
            t.outgoing = sides.outSide; t.outHandle = sides.out
        } else if self[i].easing == .hold {
            t.outgoing = .hold
        }
        return t
    }

    /// Every keyframe with handles, the curve unchanged (keyframes that have them keep theirs).
    func withHandles() -> [Keyframe] {
        var out = self
        for i in indices where out[i].temporal == nil { out[i].temporal = derivedTemporal(i) }
        return out
    }

    mutating func giveHandles(at i: Int) {
        guard indices.contains(i), self[i].temporal == nil else { return }
        self[i].temporal = derivedTemporal(i)
    }

    /// Turns the easing just set on keyframe `i` into the handles of its stretch (its outgoing side and the next
    /// keyframe's incoming one), which then follow it.
    mutating func applyEasingToHandles(at i: Int) {
        giveHandles(at: i); giveHandles(at: i + 1)
        guard let s = stretch(i) else {
            if self[i].easing == .hold { self[i].temporal?.outgoing = .hold }
            return
        }
        let sides = Self.sides(of: self[i].easing, seconds: s.seconds, delta: s.delta)
        self[i].temporal?.outgoing = sides.outSide; self[i].temporal?.outHandle = sides.out
        self[i].temporal?.mode = .broken
        self[i + 1].temporal?.incoming = sides.inSide; self[i + 1].temporal?.inHandle = sides.in
        self[i + 1].temporal?.mode = .broken
    }

    /// The speed an auto Bézier keyframe gets: the slope between its neighbours, limited so the curve never
    /// overshoots (0 at a peak or a dip, Fritsch–Carlson's bound elsewhere); at an end, the straight slope to its
    /// one neighbour.
    func autoSpeed(_ i: Int) -> Double {
        let hasPrev = i > 0, hasNext = i + 1 < count
        switch (hasPrev, hasNext) {
        case (true, true):
            let left = chordSpeed(i - 1), right = chordSpeed(i)
            guard left * right > 0 else { return 0 }
            let span = (self[i + 1].time - self[i - 1].time).seconds
            let s = span > 0 ? (self[i + 1].value - self[i - 1].value) / span : 0
            let limit = 3 * Swift.min(abs(left), abs(right))
            return Swift.min(Swift.max(s, -limit), limit)
        case (true, false): return chordSpeed(i - 1)
        case (false, true): return chordSpeed(i)
        default: return 0
        }
    }

    /// After any change: auto keyframes get their speeds again, and every stretch's easing follows its handles
    /// (as close as a curve from 0 to 1 can be), for versions that only know easing.
    mutating func resolveHandles() {
        for i in indices {
            guard var t = self[i].temporal else { continue }
            if t.mode == .auto {
                let s = autoSpeed(i)
                t.incoming = .bezier
                if t.outgoing != .hold { t.outgoing = .bezier }
                t.inHandle = TemporalHandle(speed: s); t.outHandle = TemporalHandle(speed: s)
            }
            if t.incoming == .hold { t.incoming = .linear }
            t.inHandle = t.inHandle.clamped; t.outHandle = t.outHandle.clamped
            self[i].temporal = t
        }
        for i in indices.dropLast() {
            guard self[i].temporal != nil, self[i + 1].temporal != nil else { continue }
            self[i].easing = Self.easing(of: CurveSegment(self[i], self[i + 1]))
        }
    }

    /// The easing (0 → 1) closest to a stretch: handles scaled by its value change, y kept inside the easing's range.
    static func easing(of s: CurveSegment) -> Easing {
        if s.hold { return .hold }
        let d = s.v1 - s.v0
        // No change worth the name (rounding noise, e.g. two path points in the same place): its shape would be
        // noise divided by noise.
        guard d.isFinite, abs(d) > 1e-9 * Swift.max(1, abs(s.v0), abs(s.v1)) else {
            return named(EasingControlPoints(x1: s.x1, y1: 0, x2: s.x2, y2: 1))
        }
        let p = EasingControlPoints(x1: s.x1, y1: (s.c1 - s.v0) / d, x2: s.x2, y2: (s.c2 - s.v0) / d)
        return named(p)
    }

    /// The named curve these handles are (up to rounding), else a custom one. Straight handles anywhere on the
    /// line are linear.
    private static func named(_ p: EasingControlPoints) -> Easing {
        func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }
        if near(p.x1, p.y1), near(p.x2, p.y2) { return .linear }
        for e in Easing.presets {
            guard let q = e.controlPoints else { continue }
            if near(p.x1, q.x1), near(p.y1, q.y1), near(p.x2, q.x2), near(p.y2, q.y2) { return e }
        }
        return Easing(controlPoints: p)
    }

    /// Sets the interpolation of keyframe `i` (with handles from then on).
    mutating func setInterpolation(_ kind: KeyframeInterpolation, at i: Int) {
        guard indices.contains(i) else { return }
        if !usesHandles { self = withHandles() } else { giveHandles(at: i) }
        var t = self[i].temporal!
        let chordIn = i > 0 ? chordSpeed(i - 1) : 0, chordOut = chordSpeed(i)
        func bezierBoth() {
            if t.incoming != .bezier { t.inHandle = TemporalHandle(speed: chordIn) }
            if t.outgoing != .bezier { t.outHandle = TemporalHandle(speed: chordOut) }
            t.incoming = .bezier; t.outgoing = .bezier
        }
        switch kind {
        case .linear:
            t = KeyframeTemporal(incoming: .linear, outgoing: .linear, mode: .broken,
                                 inHandle: TemporalHandle(speed: chordIn), outHandle: TemporalHandle(speed: chordOut))
        case .bezier:
            bezierBoth(); t.mode = .broken
        case .continuousBezier:
            let wasBezier = t.incoming == .bezier && t.outgoing == .bezier
            bezierBoth()
            let s = wasBezier ? (t.inHandle.speed + t.outHandle.speed) / 2 : autoSpeed(i)
            t.inHandle.speed = s; t.outHandle.speed = s; t.mode = .continuous
        case .autoBezier:
            bezierBoth(); t.mode = .auto
        case .hold:
            t.outgoing = .hold
            if t.mode == .continuous { t.mode = .broken }
        case .easeIn:
            t.incoming = .bezier; t.inHandle = TemporalHandle(speed: 0)
            if t.outgoing == .hold { t.outgoing = .linear }
            t.mode = .broken
        case .easeOut:
            t.outgoing = .bezier; t.outHandle = TemporalHandle(speed: 0)
            t.mode = .broken
        case .easyEase:
            t.incoming = .bezier; t.outgoing = .bezier
            t.inHandle = TemporalHandle(speed: 0); t.outHandle = TemporalHandle(speed: 0)
            t.mode = .continuous
        }
        self[i].temporal = t
    }

    /// Sets one handle of keyframe `i` (its side becomes Bézier). A continuous or auto keyframe turns the other
    /// handle with it (auto becomes continuous), unless `breaking`.
    mutating func setHandle(_ side: KeyframeHandleSide, at i: Int, to handle: TemporalHandle, breaking: Bool) {
        guard indices.contains(i) else { return }
        if !usesHandles { self = withHandles() } else { giveHandles(at: i) }
        var t = self[i].temporal!
        let h = handle.clamped
        if breaking { t.mode = .broken } else if t.mode == .auto { t.mode = .continuous }
        switch side {
        case .incoming:
            t.incoming = .bezier; t.inHandle = h
            if t.mode == .continuous {
                if t.outgoing != .bezier { t.outgoing = .bezier; t.outHandle.influence = TemporalHandle.defaultInfluence }
                t.outHandle.speed = h.speed
            }
        case .outgoing:
            t.outgoing = .bezier; t.outHandle = h
            if t.mode == .continuous {
                if t.incoming != .bezier { t.incoming = .bezier; t.inHandle.influence = TemporalHandle.defaultInfluence }
                t.inHandle.speed = h.speed
            }
        }
        self[i].temporal = t
    }
}

// MARK: - Motion path

/// A clip's position follows a motion path (`ClipKeyframes.motionPath`).
public struct MotionPathSettings: Hashable, Codable, Sendable {
    /// The frame's width over its height when last edited: lengths along the path are measured as seen, in frame
    /// heights.
    public var aspect: Double

    public init(aspect: Double = 16.0 / 9) { self.aspect = aspect.isFinite && aspect > 0 ? aspect : 16.0 / 9 }

    private enum CodingKeys: String, CodingKey { case aspect }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(aspect: (try? c.decodeIfPresent(Double.self, forKey: .aspect)) ?? 16.0 / 9)
    }
}

/// How the motion path goes through a point (Premiere's spatial interpolation).
public enum SpatialInterpolation: String, Codable, CaseIterable, Sendable {
    /// A corner: straight lines to and from it.
    case linear
    /// Its own two tangents.
    case bezier
    /// One direction through the point: turning one tangent turns the other.
    case continuousBezier
    /// Smooth, worked out from the neighbouring points whenever they move.
    case autoBezier

    public var title: String {
        switch self {
        case .linear: return "Linear"
        case .bezier: return "Bezier"
        case .continuousBezier: return "Continuous Bezier"
        case .autoBezier: return "Auto Bezier"
        }
    }

    public init(from decoder: Decoder) throws {
        self = SpatialInterpolation(rawValue: (try? decoder.singleValueContainer().decode(String.self)) ?? "") ?? .autoBezier
    }
}

/// The tangents of the motion path at one of its points, in position units (Position X: frame widths, Y: frame
/// heights, y up), from the point: the curve arrives along `in` and leaves along `out`.
public struct SpatialTangents: Hashable, Codable, Sendable {
    public var interpolation: SpatialInterpolation
    public var inX: Double, inY: Double
    public var outX: Double, outY: Double
    /// Roving (After Effects): the keyframe's time is worked out so the speed along the path stays even through it.
    /// Never on the first or last point.
    public var roving: Bool

    public init(interpolation: SpatialInterpolation = .autoBezier, inX: Double = 0, inY: Double = 0, outX: Double = 0,
                outY: Double = 0, roving: Bool = false) {
        self.interpolation = interpolation
        func f(_ v: Double) -> Double { v.isFinite ? min(max(v, -400), 400) : 0 }
        self.inX = f(inX); self.inY = f(inY); self.outX = f(outX); self.outY = f(outY); self.roving = roving
    }

    var isSound: Bool { self == SpatialTangents(interpolation: interpolation, inX: inX, inY: inY, outX: outX, outY: outY, roving: roving) }

    private enum CodingKeys: String, CodingKey { case interpolation, inX, inY, outX, outY, roving }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func d(_ k: CodingKeys) -> Double { (try? c.decodeIfPresent(Double.self, forKey: k)) ?? 0 }
        self.init(interpolation: (try? c.decodeIfPresent(SpatialInterpolation.self, forKey: .interpolation)) ?? .autoBezier,
                  inX: d(.inX), inY: d(.inY), outX: d(.outX), outY: d(.outY),
                  roving: (try? c.decodeIfPresent(Bool.self, forKey: .roving)) ?? false)
    }
}

/// A point of the frame in position units.
public struct PathPoint: Hashable, Sendable {
    public var x: Double, y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
    static func + (a: PathPoint, b: PathPoint) -> PathPoint { PathPoint(x: a.x + b.x, y: a.y + b.y) }
    static func - (a: PathPoint, b: PathPoint) -> PathPoint { PathPoint(x: a.x - b.x, y: a.y - b.y) }
    static func * (a: PathPoint, k: Double) -> PathPoint { PathPoint(x: a.x * k, y: a.y * k) }
}

/// The motion path's curve: one cubic Bézier per stretch between position keyframes.
struct PathGeometry {
    let points: [PathPoint]
    let tangents: [(in: PathPoint, out: PathPoint)]
    let aspect: Double
    static let steps = 64

    /// Nil unless the clip's position follows a motion path through at least two keyframes at the same times.
    init?(_ k: ClipKeyframes) {
        guard let settings = k.motionPath, k.x.count >= 2, k.x.count == k.y.count,
              zip(k.x, k.y).allSatisfy({ $0.time == $1.time }) else { return nil }
        points = zip(k.x, k.y).map { PathPoint(x: $0.value, y: $1.value) }
        tangents = k.x.map { key in
            guard let s = key.spatial, s.interpolation != .linear else { return (PathPoint(x: 0, y: 0), PathPoint(x: 0, y: 0)) }
            return (PathPoint(x: s.inX, y: s.inY), PathPoint(x: s.outX, y: s.outY))
        }
        aspect = settings.aspect
    }

    func controls(_ i: Int) -> (PathPoint, PathPoint, PathPoint, PathPoint) {
        (points[i], points[i] + tangents[i].out, points[i + 1] + tangents[i + 1].in, points[i + 1])
    }

    func point(_ i: Int, _ t: Double) -> PathPoint {
        let (p0, p1, p2, p3) = controls(i)
        let u = 1 - t
        return p0 * (u * u * u) + p1 * (3 * u * u * t) + p2 * (3 * u * t * t) + p3 * (t * t * t)
    }

    /// Distance as seen: x in frame widths counts `aspect` times a frame height.
    func distance(_ a: PathPoint, _ b: PathPoint) -> Double {
        let dx = (b.x - a.x) * aspect, dy = b.y - a.y
        return (dx * dx + dy * dy).squareRoot()
    }

    /// The length run so far at each of `steps` + 1 even steps of the stretch's parameter.
    /// A stretch whose ends and tangents are all at one place has no length (summed, the curve's rounding would give
    /// it about 1e-15, which the timing along the path then divides by).
    func lengths(_ i: Int) -> [Double] {
        let (p0, p1, p2, p3) = controls(i)
        if p0 == p1, p0 == p2, p0 == p3 { return [Double](repeating: 0, count: Self.steps + 1) }
        var out = [0.0]
        out.reserveCapacity(Self.steps + 1)
        var last = point(i, 0)
        for s in 1...Self.steps {
            let p = point(i, Double(s) / Double(Self.steps))
            out.append(out[s - 1] + distance(last, p))
            last = p
        }
        return out
    }

    func length(_ i: Int) -> Double { lengths(i).last! }

    /// The point a distance along stretch `i` (kept inside it).
    func point(_ i: Int, distance s: Double, lengths table: [Double]) -> PathPoint {
        let total = table.last!
        guard total > 0 else { return point(i, s <= 0 ? 0 : 1) }
        let d = min(max(s, 0), total)
        var low = 0, high = Self.steps
        while high - low > 1 {
            let mid = (low + high) / 2
            if table[mid] <= d { low = mid } else { high = mid }
        }
        let piece = table[high] - table[low]
        let f = piece > 0 ? (d - table[low]) / piece : 0
        return point(i, (Double(low) + f) / Double(Self.steps))
    }

    /// Auto tangents for point `i`: along the line from the point before to the one after, each as long as a third
    /// of its own stretch's share (so short stretches don't loop); none at the ends.
    func autoTangents(_ i: Int) -> (in: PathPoint, out: PathPoint) {
        guard i > 0, i + 1 < points.count else { return (PathPoint(x: 0, y: 0), PathPoint(x: 0, y: 0)) }
        let dir = points[i + 1] - points[i - 1]
        let a = distance(points[i - 1], points[i]), b = distance(points[i], points[i + 1])
        guard a + b > 0 else { return (PathPoint(x: 0, y: 0), PathPoint(x: 0, y: 0)) }
        return (dir * (-a / (a + b) / 3), dir * (b / (a + b) / 3))
    }
}

extension ClipKeyframes {
    /// Whether the position follows a motion path now (it is on, with at least two keyframes at the same times in
    /// Position X and Y).
    public var followsMotionPath: Bool { PathGeometry(self) != nil }

    /// The position at a source time along the motion path; nil when it doesn't follow one.
    func motionPathPosition(atSource time: Time) -> PathPoint? {
        guard let g = PathGeometry(self) else { return nil }
        if time <= x[0].time { return g.points[0] }
        if time >= x[x.count - 1].time { return g.points[g.points.count - 1] }
        let i = Keyframe.segmentIndex(x, at: time)
        let table = g.lengths(i)
        var a = x[i], b = x[i + 1]
        a.value = 0; b.value = table.last!
        let s = Keyframe.value([a, b], at: time, fallback: 0)
        return g.point(i, distance: s, lengths: table)
    }

    /// The Position X keyframes with the distance along the path (frame heights) as their value: the position's
    /// timing on a motion path. Nil without one.
    func pathDistanceKeys() -> [Keyframe]? {
        guard let g = PathGeometry(self) else { return nil }
        var out = x
        var run = 0.0
        for i in out.indices {
            out[i].value = run
            if i + 1 < out.count { run += g.length(i) }
        }
        return out
    }

    /// Puts timing edited on the distance keys (`pathDistanceKeys`) back on the Position X keyframes, and their
    /// times on Position Y's too.
    mutating func applyPathTiming(_ keys: [Keyframe]) {
        guard keys.count == x.count else { return }
        for i in keys.indices {
            x[i].time = keys[i].time; x[i].temporal = keys[i].temporal; x[i].easing = keys[i].easing
            if i < y.count { y[i].time = keys[i].time }
        }
    }
}

extension Clip {
    /// After any change to the position's keyframes while a motion path is on: Position X and Y get keyframes at
    /// the same times (a missing one takes the value there), every point gets tangents (auto ones worked out
    /// again), roving points their times, and the timing's automatic handles their speeds.
    mutating func syncMotionPath() {
        guard keyframes.motionPath != nil else { return }
        if keyframes.x.isEmpty && keyframes.y.isEmpty { return }
        let times = Set(keyframes.x.map(\.time)).union(keyframes.y.map(\.time)).sorted()
        func filled(_ keys: [Keyframe], fallback: Double) -> [Keyframe] {
            var byTime = Dictionary(keys.map { ($0.time, $0) }, uniquingKeysWith: { a, _ in a })
            for t in times where byTime[t] == nil {
                byTime[t] = Keyframe(time: t, value: Keyframe.value(keys, at: t, fallback: fallback),
                                     temporal: keys.usesHandles ? KeyframeTemporal() : nil)
            }
            return times.map { byTime[$0]! }
        }
        keyframes.x = filled(keyframes.x, fallback: transform.x)
        keyframes.y = filled(keyframes.y, fallback: transform.y)
        let n = keyframes.x.count
        for i in 0..<n {
            if keyframes.x[i].spatial == nil { keyframes.x[i].spatial = SpatialTangents() }
            if i == 0 || i == n - 1 { keyframes.x[i].spatial?.roving = false }
            keyframes.y[i].spatial = nil
        }
        guard n >= 2, var g = PathGeometry(keyframes) else { return }
        // Auto tangents (from the points alone, so in one pass).
        for i in 0..<n where keyframes.x[i].spatial?.interpolation == .autoBezier {
            let t = g.autoTangents(i)
            keyframes.x[i].spatial?.inX = t.in.x; keyframes.x[i].spatial?.inY = t.in.y
            keyframes.x[i].spatial?.outX = t.out.x; keyframes.x[i].spatial?.outY = t.out.y
        }
        g = PathGeometry(keyframes)!
        // Roving: each run of roving points between two fixed ones gets times in step with the distance, and
        // straight timing through it, so the speed along the path stays even.
        var lengths: [Double] = []
        for i in 0..<(n - 1) { lengths.append(g.length(i)) }
        var start = 0
        while start < n - 1 {
            var end = start + 1
            while end < n - 1, keyframes.x[end].spatial?.roving == true { end += 1 }
            if end > start + 1 { rove(from: start, to: end, lengths: lengths) }
            start = end
        }
        // The timing along the path (in distance units).
        if var keys = keyframes.pathDistanceKeys(), keys.usesHandles {
            for i in keys.indices { keys.giveHandles(at: i) }
            keys.resolveHandles()
            keyframes.applyPathTiming(keys)
        }
    }

    private mutating func rove(from a: Int, to b: Int, lengths: [Double]) {
        let ta = keyframes.x[a].time, tb = keyframes.x[b].time
        let span = (tb - ta).flicks
        guard span > Int64(b - a) else { return }
        var cumulative = [0.0]
        for i in a..<b { cumulative.append(cumulative.last! + lengths[i]) }
        let total = cumulative.last!
        var previous = ta
        for i in (a + 1)..<b {
            let share = total > 0 ? cumulative[i - a] / total : Double(i - a) / Double(b - a)
            var t = ta + Time(flicks: Int64((Double(span) * share).rounded()))
            t = max(t, previous + Time(flicks: 1))
            t = min(t, tb - Time(flicks: Int64(b - i)))
            keyframes.x[i].time = t; keyframes.y[i].time = t
            previous = t
        }
        for i in a...b {
            if i < b { keyframes.x[i].easing = .linear }
            guard keyframes.x[i].temporal != nil else { continue }
            if i > a { keyframes.x[i].temporal?.incoming = .linear }
            if i < b { keyframes.x[i].temporal?.outgoing = .linear }
            if keyframes.x[i].temporal?.mode == .auto || keyframes.x[i].temporal?.mode == .continuous {
                keyframes.x[i].temporal?.mode = .broken
            }
        }
        if keyframes.x.usesHandles {
            for i in a..<b where keyframes.x[i].temporal == nil || keyframes.x[i + 1].temporal == nil {
                keyframes.x.giveHandles(at: i); keyframes.x.giveHandles(at: i + 1)
                keyframes.x[i].temporal?.outgoing = .linear; keyframes.x[i + 1].temporal?.incoming = .linear
            }
        }
    }
}
