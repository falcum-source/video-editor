import Foundation

/// How a value goes from one keyframe to the next, applied from the earlier keyframe to the next one.
///
/// Every curve but `hold` is a cubic Bézier from (0, 0) to (1, 1) with two handles, as in CSS `cubic-bezier()`:
/// x is the share of the time between the two keyframes, y the share of the way from the earlier value to the next.
/// - `x1`, `x2` are kept inside 0…1, so the curve never goes back in time.
/// - `y1`, `y2` may go past the ends, inside −1…2 (`Easing.handleY`), so a value can overshoot and come back
///   (a bounce). The value it gives is then kept inside the setting's range by whatever uses it.
///
/// Saved as before for the named ones (`"linear"`, `"hold"`, `"easeInOut"`, `"easeIn"`, `"easeOut"`), so older
/// project files open unchanged; a custom curve is saved as `{"cubicBezier": {"x1": …, "y1": …, "x2": …, "y2": …}}`.
public enum Easing: Hashable, Sendable {
    case linear
    /// Stays at this keyframe's value until the next one.
    case hold
    /// Starts slowly (CSS `ease-in`: 0.42, 0, 1, 1).
    case easeIn
    /// Ends slowly (CSS `ease-out`: 0, 0, 0.58, 1).
    case easeOut
    /// Starts and ends slowly: smoothstep, which is exactly the curve with handles 1/3, 0, 2/3, 1. Kept as it was
    /// so projects made before the other curves look the same.
    case easeInOut
    /// A curve with its own two handles. Use `Easing(controlPoints:)` (or `normalized`) to keep them in range.
    case cubicBezier(x1: Double, y1: Double, x2: Double, y2: Double)

    /// How far a handle's y may go: past 0…1 for an overshoot.
    public static let handleY: ClosedRange<Double> = -1...2

    /// The named curves, in the order to offer them. A custom curve is added by the interface.
    public static let presets: [Easing] = [.linear, .hold, .easeIn, .easeOut, .easeInOut]
    /// The named curves (`presets`), for screens written before custom curves.
    public static var allCases: [Easing] { presets }

    public var title: String {
        switch self {
        case .linear: return "Linear"
        case .hold: return "Hold"
        case .easeIn: return "Ease in"
        case .easeOut: return "Ease out"
        case .easeInOut: return "Ease in and out"
        case .cubicBezier: return "Custom"
        }
    }

    /// A curve with handles the user set.
    public var isCustom: Bool {
        if case .cubicBezier = self { return true }
        return false
    }

    /// The two handles of the curve, for drawing it and dragging them; nil for `hold`, which has no curve.
    public var controlPoints: EasingControlPoints? {
        switch self {
        case .linear: return EasingControlPoints(x1: 0, y1: 0, x2: 1, y2: 1)
        case .hold: return nil
        case .easeIn: return EasingControlPoints(x1: 0.42, y1: 0, x2: 1, y2: 1)
        case .easeOut: return EasingControlPoints(x1: 0, y1: 0, x2: 0.58, y2: 1)
        case .easeInOut: return EasingControlPoints(x1: 1.0 / 3, y1: 0, x2: 2.0 / 3, y2: 1)
        case let .cubicBezier(x1, y1, x2, y2): return EasingControlPoints(x1: x1, y1: y1, x2: x2, y2: y2)
        }
    }

    /// The curve for two handles (kept in range): a named one when the handles are exactly its own, else custom.
    public init(controlPoints: EasingControlPoints) {
        let p = controlPoints.clamped
        if let named = Easing.presets.first(where: { $0.controlPoints == p }) {
            self = named
        } else {
            self = .cubicBezier(x1: p.x1, y1: p.y1, x2: p.x2, y2: p.y2)
        }
    }

    /// The same curve with its handles in range (x 0…1, y −1…2; a handle that isn't a number goes to linear's).
    public var normalized: Easing {
        guard case let .cubicBezier(x1, y1, x2, y2) = self else { return self }
        return .cubicBezier(x1: EasingControlPoints.x(x1, 0), y1: EasingControlPoints.y(y1, 0),
                            x2: EasingControlPoints.x(x2, 1), y2: EasingControlPoints.y(y2, 1))
    }

    /// Its handles are in range (always for the named ones).
    var isSound: Bool { self == normalized }

    /// The share of the way from the earlier value to the next at a share `x` (0…1) of the time between them.
    /// 0 at 0 and 1 at 1; between, a custom curve may go past 0…1.
    public func progress(_ x: Double) -> Double {
        guard x > 0 else { return 0 }
        guard x < 1 else { return 1 }
        switch self {
        case .linear: return x
        case .hold: return 0
        case .easeInOut: return x * x * (3 - 2 * x)
        case .easeIn, .easeOut, .cubicBezier:
            guard let p = normalized.controlPoints else { return x }
            return UnitBezier(p).y(atX: x)
        }
    }
}

/// The two handles of an easing curve that runs from (0, 0) to (1, 1); see `Easing`.
public struct EasingControlPoints: Hashable, Sendable {
    public var x1: Double, y1: Double, x2: Double, y2: Double

    public init(x1: Double, y1: Double, x2: Double, y2: Double) {
        self.x1 = x1; self.y1 = y1; self.x2 = x2; self.y2 = y2
    }

    /// x inside 0…1, y inside −1…2.
    public var clamped: EasingControlPoints {
        EasingControlPoints(x1: Self.x(x1, 0), y1: Self.y(y1, 0), x2: Self.x(x2, 1), y2: Self.y(y2, 1))
    }

    static func x(_ v: Double, _ fallback: Double) -> Double { v.isFinite ? min(max(v, 0), 1) : fallback }
    static func y(_ v: Double, _ fallback: Double) -> Double {
        v.isFinite ? min(max(v, Easing.handleY.lowerBound), Easing.handleY.upperBound) : fallback
    }
}

extension Easing: Codable {
    private enum Name: String { case linear, hold, easeIn, easeOut, easeInOut }
    private enum CodingKeys: String, CodingKey { case cubicBezier }
    private enum PointKeys: String, CodingKey { case x1, y1, x2, y2 }

    public init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(), let raw = try? single.decode(String.self) {
            // A curve name from a newer version opens as linear rather than not opening the project.
            switch Name(rawValue: raw) ?? .linear {
            case .linear: self = .linear
            case .hold: self = .hold
            case .easeIn: self = .easeIn
            case .easeOut: self = .easeOut
            case .easeInOut: self = .easeInOut
            }
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let p = try c.nestedContainer(keyedBy: PointKeys.self, forKey: .cubicBezier)
        self = Easing.cubicBezier(x1: try p.decode(Double.self, forKey: .x1), y1: try p.decode(Double.self, forKey: .y1),
                                  x2: try p.decode(Double.self, forKey: .x2), y2: try p.decode(Double.self, forKey: .y2))
            .normalized
    }

    public func encode(to encoder: Encoder) throws {
        let name: Name
        switch self {
        case .linear: name = .linear
        case .hold: name = .hold
        case .easeIn: name = .easeIn
        case .easeOut: name = .easeOut
        case .easeInOut: name = .easeInOut
        case let .cubicBezier(x1, y1, x2, y2):
            var c = encoder.container(keyedBy: CodingKeys.self)
            var p = c.nestedContainer(keyedBy: PointKeys.self, forKey: .cubicBezier)
            try p.encode(x1, forKey: .x1); try p.encode(y1, forKey: .y1)
            try p.encode(x2, forKey: .x2); try p.encode(y2, forKey: .y2)
            return
        }
        var c = encoder.singleValueContainer()
        try c.encode(name.rawValue)
    }
}

/// A cubic Bézier from (0, 0) to (1, 1), solved for y at an x the way WebKit does for CSS `cubic-bezier()`: a few
/// Newton steps, and bisection when they don't settle (flat spots in x).
struct UnitBezier {
    private let ax, bx, cx, ay, by, cy: Double

    init(_ p: EasingControlPoints) {
        cx = 3 * p.x1; bx = 3 * (p.x2 - p.x1) - cx; ax = 1 - cx - bx
        cy = 3 * p.y1; by = 3 * (p.y2 - p.y1) - cy; ay = 1 - cy - by
    }

    func x(_ t: Double) -> Double { ((ax * t + bx) * t + cx) * t }
    func y(_ t: Double) -> Double { ((ay * t + by) * t + cy) * t }
    func dx(_ t: Double) -> Double { (3 * ax * t + 2 * bx) * t + cx }

    /// The curve's parameter where its x is `x` (0…1). With x1 and x2 inside 0…1, x only grows with t, so there is
    /// one answer.
    func t(atX x: Double, epsilon: Double = 1e-12) -> Double {
        var t = x
        for _ in 0..<8 {
            let error = self.x(t) - x
            if abs(error) < epsilon { return t }
            let slope = dx(t)
            if abs(slope) < 1e-9 { break }
            t -= error / slope
        }
        var low = 0.0, high = 1.0
        t = min(max(t, low), high)
        for _ in 0..<64 {
            let value = self.x(t)
            if abs(value - x) < epsilon { return t }
            if value < x { low = t } else { high = t }
            t = (low + high) / 2
        }
        return t
    }

    func y(atX x: Double) -> Double { y(t(atX: x)) }

    /// The area under the curve from x = 0 to x (0…1): the integral of y dx, which is y(t)·x'(t) dt, a polynomial
    /// in t, so it is exact.
    func area(toX x: Double) -> Double {
        guard x > 0 else { return 0 }
        let t = x >= 1 ? 1 : self.t(atX: x)
        let c5 = 3 * ay * ax, c4 = 2 * ay * bx + 3 * by * ax, c3 = ay * cx + 2 * by * bx + 3 * cy * ax
        let c2 = by * cx + 2 * cy * bx, c1 = cy * cx
        return ((((c5 / 6 * t + c4 / 5) * t + c3 / 4) * t + c2 / 3) * t + c1 / 2) * t * t
    }
}

/// A value at a moment of a clip. The time is the clip's source time (`Clip.sourceTime(at:)`), so cutting, trimming
/// or changing the speed never moves a keyframe off its picture.
///
/// How the value goes on to the next keyframe: `easing` (the curve of the whole stretch, kept on the earlier
/// keyframe), or, once the keyframes of a setting were edited in the graph, the Premiere-style handles of both
/// keyframes (`temporal`, KeyframeGraph.swift). A stretch follows the handles only when both of its keyframes have
/// them; `easing` is then kept as close to them as a curve from 0 to 1 can be, for versions without handles.
public struct Keyframe: Hashable, Codable, Sendable {
    public var time: Time
    public var value: Double
    /// How the value goes from here to the next keyframe (without `temporal`).
    public var easing: Easing
    /// Interpolation and Bézier handles in time (graph editing). Nil in files from before: `easing` alone counts.
    public var temporal: KeyframeTemporal?
    /// Tangents of the motion path through this point. Only on a clip's Position X keyframes while its position
    /// follows a motion path (`ClipKeyframes.motionPath`).
    public var spatial: SpatialTangents?

    public init(time: Time, value: Double, easing: Easing = .linear, temporal: KeyframeTemporal? = nil,
                spatial: SpatialTangents? = nil) {
        self.time = time; self.value = value; self.easing = easing.normalized
        self.temporal = temporal; self.spatial = spatial
    }

    /// The value at a source time: before the first keyframe its value, after the last its value, in between by the
    /// earlier one's easing (or both keyframes' handles). `fallback` when there are none.
    static func value(_ keyframes: [Keyframe], at time: Time, fallback: Double) -> Double {
        guard let first = keyframes.first, let last = keyframes.last else { return fallback }
        if time <= first.time { return first.value }
        if time >= last.time { return last.value }
        let low = segmentIndex(keyframes, at: time)
        let a = keyframes[low], b = keyframes[low + 1]
        if a.temporal != nil, b.temporal != nil { return CurveSegment(a, b).value(at: time) }
        let span = Double((b.time - a.time).flicks)
        let f = span > 0 ? Double((time - a.time).flicks) / span : 1
        if a.easing == .hold { return a.value }
        return a.value + (b.value - a.value) * a.easing.progress(f)
    }

    /// The last keyframe at or before `time` (which is inside first…last), so the stretch is it and the next one.
    static func segmentIndex(_ keyframes: [Keyframe], at time: Time) -> Int {
        var low = 0, high = keyframes.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if keyframes[mid].time <= time { low = mid } else { high = mid - 1 }
        }
        return min(low, keyframes.count - 2)
    }
}

extension Array where Element == Keyframe {
    /// Sorted by time with no time twice, every value finite and inside `range`.
    func isSound(in range: ClosedRange<Double>) -> Bool {
        for (a, b) in zip(self, dropFirst()) where a.time >= b.time { return false }
        return allSatisfy {
            $0.value.isFinite && range.contains($0.value) && $0.easing.isSound && ($0.temporal?.isSound ?? true)
                && ($0.spatial?.isSound ?? true)
        }
    }

    /// Sets the keyframe at a time: one closer than `tolerance` is changed in place (keeping its time), else a new
    /// one is added. `easing` nil keeps the old one's easing (linear for a new one).
    mutating func set(at time: Time, value: Double, easing: Easing?, tolerance: Time) {
        let easing = easing?.normalized
        if let i = firstIndex(where: { abs(($0.time - time).flicks) < tolerance.flicks }) {
            self[i].value = value
            if let easing {
                self[i].easing = easing.normalized
                if usesHandles { applyEasingToHandles(at: i) }
            }
        } else {
            append(Keyframe(time: time, value: value, easing: easing ?? .linear))
            sort { $0.time < $1.time }
            if usesHandles, let i = firstIndex(where: { $0.time == time }) { giveHandles(at: i) }
        }
        if usesHandles { resolveHandles() }
    }

    /// Changes the easing of the keyframe at a time (within `tolerance`), keeping its value. False if there is none.
    @discardableResult
    mutating func setEasing(_ easing: Easing, at time: Time, tolerance: Time) -> Bool {
        guard let i = firstIndex(where: { abs(($0.time - time).flicks) < tolerance.flicks }) else { return false }
        self[i].easing = easing.normalized
        if usesHandles {
            applyEasingToHandles(at: i)
            resolveHandles()
        }
        return true
    }

    mutating func remove(at time: Time, tolerance: Time) {
        removeAll { abs(($0.time - time).flicks) < tolerance.flicks }
        if usesHandles { resolveHandles() }
    }
}

/// A number that may change over a clip. With no keyframes it is `value`.
public struct Animatable: Hashable, Codable, Sendable {
    public var value: Double
    /// Sorted by time, unique times.
    public var keyframes: [Keyframe]

    public init(value: Double, keyframes: [Keyframe] = []) { self.value = value; self.keyframes = keyframes }

    public var isAnimated: Bool { !keyframes.isEmpty }
    public func value(at sourceTime: Time) -> Double { Keyframe.value(keyframes, at: sourceTime, fallback: value) }
}

/// The clip settings that can be animated.
public enum ClipProperty: String, CaseIterable, Sendable {
    case opacity, volume, scale, x, y, rotation

    public var title: String {
        switch self {
        case .opacity: return "Opacity"
        case .volume: return "Volume"
        case .scale: return "Scale"
        case .x: return "Position X"
        case .y: return "Position Y"
        case .rotation: return "Rotation"
        }
    }

    /// The values a keyframe can hold.
    public var range: ClosedRange<Double> {
        switch self {
        case .opacity: return 0...1
        case .volume: return 0...4
        case .scale: return 0.01...100
        case .x, .y: return -100...100
        case .rotation: return -36_000...36_000
        }
    }

    /// Volume is the only one a sound clip has.
    var isPicture: Bool { self != .volume }
}

/// Animation of a clip's own settings. An empty list means that setting isn't animated.
public struct ClipKeyframes: Hashable, Codable, Sendable {
    public var opacity: [Keyframe]
    public var volume: [Keyframe]
    public var scale: [Keyframe]
    public var x: [Keyframe]
    public var y: [Keyframe]
    public var rotation: [Keyframe]
    /// Nil: Position X and Y animate on their own (as before). Set: the position follows a motion path through the
    /// keyframes, curved by their `spatial` tangents (kept on the X keyframes); see KeyframeGraph.swift.
    public var motionPath: MotionPathSettings?

    public init(opacity: [Keyframe] = [], volume: [Keyframe] = [], scale: [Keyframe] = [], x: [Keyframe] = [],
                y: [Keyframe] = [], rotation: [Keyframe] = [], motionPath: MotionPathSettings? = nil) {
        self.opacity = opacity; self.volume = volume; self.scale = scale; self.x = x; self.y = y
        self.rotation = rotation; self.motionPath = motionPath
    }
    public static let none = ClipKeyframes()

    public var isEmpty: Bool { ClipProperty.allCases.allSatisfy { self[$0].isEmpty } }

    public subscript(_ property: ClipProperty) -> [Keyframe] {
        get {
            switch property {
            case .opacity: return opacity
            case .volume: return volume
            case .scale: return scale
            case .x: return x
            case .y: return y
            case .rotation: return rotation
            }
        }
        set {
            switch property {
            case .opacity: opacity = newValue
            case .volume: volume = newValue
            case .scale: scale = newValue
            case .x: x = newValue
            case .y: y = newValue
            case .rotation: rotation = newValue
            }
        }
    }

    private enum CodingKeys: String, CodingKey { case opacity, volume, scale, x, y, rotation, motionPath }

    // A setting added later opens as not animated.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        opacity = try c.decodeIfPresent([Keyframe].self, forKey: .opacity) ?? []
        volume = try c.decodeIfPresent([Keyframe].self, forKey: .volume) ?? []
        scale = try c.decodeIfPresent([Keyframe].self, forKey: .scale) ?? []
        x = try c.decodeIfPresent([Keyframe].self, forKey: .x) ?? []
        y = try c.decodeIfPresent([Keyframe].self, forKey: .y) ?? []
        rotation = try c.decodeIfPresent([Keyframe].self, forKey: .rotation) ?? []
        motionPath = (try? c.decodeIfPresent(MotionPathSettings.self, forKey: .motionPath)) ?? nil
    }
}

extension Clip {
    /// The setting without animation.
    public func staticValue(of property: ClipProperty) -> Double {
        switch property {
        case .opacity: return opacity
        case .volume: return volume
        case .scale: return transform.scale
        case .x: return transform.x
        case .y: return transform.y
        case .rotation: return transform.rotation
        }
    }

    /// A setting at a TIMELINE time, with its animation applied. A curve that overshoots stays inside the
    /// setting's range.
    public func value(of property: ClipProperty, at time: Time) -> Double {
        if property == .x || property == .y, let p = keyframes.motionPathPosition(atSource: sourceTime(at: time)) {
            let v = property == .x ? p.x : p.y
            return min(max(v, property.range.lowerBound), property.range.upperBound)
        }
        let v = Keyframe.value(keyframes[property], at: sourceTime(at: time), fallback: staticValue(of: property))
        guard !keyframes[property].isEmpty else { return v }
        return min(max(v, property.range.lowerBound), property.range.upperBound)
    }

    /// At a TIMELINE time: the clip's settings with animation applied (fades not included).
    public func opacity(at time: Time) -> Double { value(of: .opacity, at: time) }
    public func volume(at time: Time) -> Double { value(of: .volume, at: time) }
    public func transform(at time: Time) -> ClipTransform {
        ClipTransform(x: value(of: .x, at: time), y: value(of: .y, at: time), scale: value(of: .scale, at: time),
                      rotation: value(of: .rotation, at: time), fit: transform.fit)
    }

    /// Keyframes closer than this in source time count as the same one: half a timeline frame.
    static func keyframeTolerance(frame: Time, speed: Double) -> Time {
        Time(flicks: max(1, frame.scaled(by: speed / 2).flicks))
    }
}

extension Project {
    /// The clip's source time for a timeline time put on the frame grid. Refused outside the clip.
    func keyframeTime(_ clip: Clip, _ time: Time) throws -> Time {
        let t = settings.frameRate.snap(time)
        guard t >= clip.start, t <= clip.end else { throw EditError.outOfRange }
        return clip.sourceTime(at: t)
    }

    /// Whether a list of keyframes has one at a timeline time of a clip (within half a frame), for showing a
    /// filled keyframe button.
    public func hasKeyframe(_ keyframes: [Keyframe], of clip: Clip, at time: Time) -> Bool {
        let t = clip.sourceTime(at: settings.frameRate.snap(time))
        let tolerance = Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed)
        return keyframes.contains { abs(($0.time - t).flicks) < tolerance.flicks }
    }

    // MARK: Clip keyframes

    /// Sets (adds or replaces) a keyframe of a clip setting at a timeline time. The value is kept inside the
    /// setting's range.
    public mutating func setKeyframe(_ property: ClipProperty, of clipID: UUID, at time: Time, value: Double,
                                     easing: Easing = .linear) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard !property.isPicture || tracks[at.track].kind == .video else { throw EditError.wrongTrackKind }
        guard value.isFinite else { throw EditError.outOfRange }
        let clip = tracks[at.track].clips[at.clip]
        let t = try keyframeTime(clip, time)
        let v = min(max(value, property.range.lowerBound), property.range.upperBound)
        tracks[at.track].clips[at.clip].keyframes[property]
            .set(at: t, value: v, easing: easing, tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        if property == .x || property == .y { tracks[at.track].clips[at.clip].syncMotionPath() }
    }

    /// Changes how a clip setting goes on from its keyframe at a timeline time, keeping its value. Nothing happens
    /// when there is no keyframe there.
    public mutating func setKeyframeEasing(_ easing: Easing, _ property: ClipProperty, of clipID: UUID,
                                           at time: Time) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        let clip = tracks[at.track].clips[at.clip]
        let t = clip.sourceTime(at: settings.frameRate.snap(time))
        // On a motion path the position's timing is Position X's (along the path).
        let timed: ClipProperty = property == .y && clip.keyframes.motionPath != nil ? .x : property
        tracks[at.track].clips[at.clip].keyframes[timed]
            .setEasing(easing, at: t, tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        if property == .x || property == .y { tracks[at.track].clips[at.clip].syncMotionPath() }
    }

    /// Removes a clip setting's keyframe at a timeline time, if there is one.
    public mutating func removeKeyframe(_ property: ClipProperty, of clipID: UUID, at time: Time) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        let clip = tracks[at.track].clips[at.clip]
        let t = clip.sourceTime(at: settings.frameRate.snap(time))
        let tolerance = Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed)
        tracks[at.track].clips[at.clip].keyframes[property].remove(at: t, tolerance: tolerance)
        // On a motion path a point is both: it goes from Position X and Y.
        if property == .x || property == .y, clip.keyframes.motionPath != nil {
            tracks[at.track].clips[at.clip].keyframes[property == .x ? .y : .x].remove(at: t, tolerance: tolerance)
            tracks[at.track].clips[at.clip].syncMotionPath()
        }
    }

    /// Stops animating a clip setting: it goes back to its plain value.
    public mutating func clearKeyframes(_ property: ClipProperty, of clipID: UUID) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        tracks[at.track].clips[at.clip].keyframes[property] = []
        // A motion path is the two together.
        if property == .x || property == .y, tracks[at.track].clips[at.clip].keyframes.motionPath != nil {
            tracks[at.track].clips[at.clip].keyframes[property == .x ? .y : .x] = []
        }
    }
}
