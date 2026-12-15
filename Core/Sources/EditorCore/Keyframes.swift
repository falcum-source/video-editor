import Foundation

/// How a value goes from one keyframe to the next: a curve from 0 at the earlier keyframe to 1 at the next, over the
/// time between them (`progress`).
///
/// Saved as before for the first three ("linear", "hold", "easeInOut"), so older projects open unchanged; "easeIn"
/// and "easeOut" are saved as words too, and a custom curve as `{"cubicBezier":{"x1":…,"y1":…,"x2":…,"y2":…}}`.
public enum Easing: Hashable, Codable, CaseIterable, Sendable {
    case linear
    /// Stays at this keyframe's value until the next one.
    case hold
    /// Starts slowly and speeds up (t²).
    case easeIn
    /// Starts fast and slows down to the next keyframe (1 − (1 − t)²).
    case easeOut
    /// Starts and ends slowly (smoothstep).
    case easeInOut
    /// A curve drawn by two handles, as in CSS `cubic-bezier()`: the curve goes from (0, 0) to (1, 1) pulled
    /// towards (x1, y1) and (x2, y2); x is time, y is the way from this keyframe's value to the next one's.
    /// x is kept in 0…1; y may go a little past (`bezierYRange`) to overshoot and come back.
    case cubicBezier(x1: Double, y1: Double, x2: Double, y2: Double)

    /// The named curves, for a picker. A custom curve isn't among them (`isCustom`).
    public static var allCases: [Easing] { [.linear, .hold, .easeIn, .easeOut, .easeInOut] }

    /// How far past 0…1 a custom curve's handles may pull the value.
    public static let bezierYRange: ClosedRange<Double> = -1...2

    /// A custom curve with its handles kept where they may be (a number that isn't one makes it a straight line).
    public static func curve(x1: Double, y1: Double, x2: Double, y2: Double) -> Easing {
        Easing.cubicBezier(x1: x1, y1: y1, x2: x2, y2: y2).normalized
    }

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

    public var isCustom: Bool { if case .cubicBezier = self { return true } else { return false } }

    /// The two handles that draw this curve exactly, for showing it and for starting a custom curve from it. Hold
    /// has none: it is a jump, not a curve.
    public var controlPoints: (x1: Double, y1: Double, x2: Double, y2: Double)? {
        switch normalized {
        case .linear: return (1.0 / 3, 1.0 / 3, 2.0 / 3, 2.0 / 3)
        case .hold: return nil
        case .easeIn: return (1.0 / 3, 0, 2.0 / 3, 1.0 / 3)
        case .easeOut: return (1.0 / 3, 2.0 / 3, 2.0 / 3, 1)
        case .easeInOut: return (1.0 / 3, 0, 2.0 / 3, 1)
        case let .cubicBezier(x1, y1, x2, y2): return (x1, y1, x2, y2)
        }
    }

    /// The same curve with a custom curve's handles inside their limits; a handle that isn't a number makes the
    /// curve a straight line.
    public var normalized: Easing {
        guard case let .cubicBezier(x1, y1, x2, y2) = self else { return self }
        guard [x1, y1, x2, y2].allSatisfy(\.isFinite) else { return .cubicBezier(x1: 0, y1: 0, x2: 1, y2: 1) }
        let y = Easing.bezierYRange
        return .cubicBezier(x1: min(max(x1, 0), 1), y1: min(max(y1, y.lowerBound), y.upperBound),
                            x2: min(max(x2, 0), 1), y2: min(max(y2, y.lowerBound), y.upperBound))
    }

    /// The way from one keyframe's value to the next (0…1, a custom curve may overshoot) at a fraction `t` of the
    /// time between them. Every animated value — clip settings, effects, masks, sound — goes through this.
    public func progress(_ t: Double) -> Double {
        guard t.isFinite else { return 0 }
        let t = min(max(t, 0), 1)
        switch normalized {
        case .linear: return t
        case .hold: return t >= 1 ? 1 : 0
        case .easeIn: return t * t
        case .easeOut: return t * (2 - t)
        case .easeInOut: return t * t * (3 - 2 * t)
        case let .cubicBezier(x1, y1, x2, y2):
            if t == 0 || t == 1 { return t }
            return Easing.bezier(at: t, x1: x1, y1: y1, x2: x2, y2: y2)
        }
    }

    /// The height of a curve from (0, 0) to (1, 1) with handles (x1, y1), (x2, y2), where it is `x` across. With
    /// both x in 0…1 the curve never goes back, so there is one answer: found by Newton's method, or by halving
    /// when that doesn't settle (as browsers do for CSS).
    static func bezier(at x: Double, x1: Double, y1: Double, x2: Double, y2: Double) -> Double {
        // Each coordinate as a cubic in the curve's own parameter s: ((a·s + b)·s + c)·s.
        let cx = 3 * x1, bx = 3 * (x2 - x1) - cx, ax = 1 - cx - bx
        let cy = 3 * y1, by = 3 * (y2 - y1) - cy, ay = 1 - cy - by
        func xAt(_ s: Double) -> Double { ((ax * s + bx) * s + cx) * s }
        func yAt(_ s: Double) -> Double { ((ay * s + by) * s + cy) * s }
        func slope(_ s: Double) -> Double { (3 * ax * s + 2 * bx) * s + cx }

        let epsilon = 1e-9
        var s = x
        for _ in 0..<8 {
            let error = xAt(s) - x
            if abs(error) < epsilon { return yAt(s) }
            let d = slope(s)
            if abs(d) < 1e-6 { break }
            s -= error / d
        }
        var low = 0.0, high = 1.0
        s = x
        for _ in 0..<60 {
            let found = xAt(s)
            if abs(found - x) < epsilon { break }
            if found < x { low = s } else { high = s }
            s = (low + high) / 2
        }
        return yAt(s)
    }

    private enum CodingKeys: String, CodingKey { case cubicBezier }
    private enum PointKeys: String, CodingKey { case x1, y1, x2, y2 }

    public init(from decoder: Decoder) throws {
        if let word = try? decoder.singleValueContainer().decode(String.self) {
            switch word {
            case "linear": self = .linear
            case "hold": self = .hold
            case "easeIn": self = .easeIn
            case "easeOut": self = .easeOut
            case "easeInOut": self = .easeInOut
            // A curve from a newer version of the app opens as a straight line rather than not at all.
            default: self = .linear
            }
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let p = try c.nestedContainer(keyedBy: PointKeys.self, forKey: .cubicBezier)
        self = Easing.curve(x1: try p.decode(Double.self, forKey: .x1), y1: try p.decode(Double.self, forKey: .y1),
                            x2: try p.decode(Double.self, forKey: .x2), y2: try p.decode(Double.self, forKey: .y2))
    }

    public func encode(to encoder: Encoder) throws {
        let word: String
        switch normalized {
        case .linear: word = "linear"
        case .hold: word = "hold"
        case .easeIn: word = "easeIn"
        case .easeOut: word = "easeOut"
        case .easeInOut: word = "easeInOut"
        case let .cubicBezier(x1, y1, x2, y2):
            var c = encoder.container(keyedBy: CodingKeys.self)
            var p = c.nestedContainer(keyedBy: PointKeys.self, forKey: .cubicBezier)
            try p.encode(x1, forKey: .x1); try p.encode(y1, forKey: .y1)
            try p.encode(x2, forKey: .x2); try p.encode(y2, forKey: .y2)
            return
        }
        var c = encoder.singleValueContainer()
        try c.encode(word)
    }
}

/// A value at a moment of a clip. The time is the clip's source time (`Clip.sourceTime(at:)`), so cutting, trimming
/// or changing the speed never moves a keyframe off its picture.
public struct Keyframe: Hashable, Codable, Sendable {
    public var time: Time
    public var value: Double
    /// How the value goes from here to the next keyframe.
    public var easing: Easing

    public init(time: Time, value: Double, easing: Easing = .linear) {
        self.time = time; self.value = value; self.easing = easing.normalized
    }

    /// The value at a source time: before the first keyframe its value, after the last its value, in between by the
    /// earlier one's easing. `fallback` when there are none.
    static func value(_ keyframes: [Keyframe], at time: Time, fallback: Double) -> Double {
        guard let first = keyframes.first, let last = keyframes.last else { return fallback }
        if time <= first.time { return first.value }
        if time >= last.time { return last.value }
        // The last keyframe at or before `time`.
        var low = 0, high = keyframes.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if keyframes[mid].time <= time { low = mid } else { high = mid - 1 }
        }
        let a = keyframes[low], b = keyframes[low + 1]
        let span = Double((b.time - a.time).flicks)
        let f = span > 0 ? Double((time - a.time).flicks) / span : 1
        if a.easing == .hold { return a.value }
        return a.value + (b.value - a.value) * a.easing.progress(f)
    }
}

extension Array where Element == Keyframe {
    /// Sorted by time with no time twice, every value finite and inside `range`.
    func isSound(in range: ClosedRange<Double>) -> Bool {
        for (a, b) in zip(self, dropFirst()) where a.time >= b.time { return false }
        return allSatisfy { $0.value.isFinite && range.contains($0.value) }
    }

    /// Sets the keyframe at a time: one closer than `tolerance` is changed in place (keeping its time), else a new
    /// one is added. `easing` nil keeps the old one's easing (linear for a new one).
    mutating func set(at time: Time, value: Double, easing: Easing?, tolerance: Time) {
        if let i = firstIndex(where: { abs(($0.time - time).flicks) < tolerance.flicks }) {
            self[i].value = value
            if let easing { self[i].easing = easing.normalized }
        } else {
            append(Keyframe(time: time, value: value, easing: easing ?? .linear))
            sort { $0.time < $1.time }
        }
    }

    /// Changes the easing of the keyframe at a time (within `tolerance`), keeping its value. Nothing if there is
    /// none there.
    mutating func setEasing(_ easing: Easing, at time: Time, tolerance: Time) {
        guard let i = firstIndex(where: { abs(($0.time - time).flicks) < tolerance.flicks }) else { return }
        self[i].easing = easing.normalized
    }

    mutating func remove(at time: Time, tolerance: Time) {
        removeAll { abs(($0.time - time).flicks) < tolerance.flicks }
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

    public init(opacity: [Keyframe] = [], volume: [Keyframe] = [], scale: [Keyframe] = [], x: [Keyframe] = [],
                y: [Keyframe] = [], rotation: [Keyframe] = []) {
        self.opacity = opacity; self.volume = volume; self.scale = scale; self.x = x; self.y = y
        self.rotation = rotation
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

    private enum CodingKeys: String, CodingKey { case opacity, volume, scale, x, y, rotation }

    // A setting added later opens as not animated.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        opacity = try c.decodeIfPresent([Keyframe].self, forKey: .opacity) ?? []
        volume = try c.decodeIfPresent([Keyframe].self, forKey: .volume) ?? []
        scale = try c.decodeIfPresent([Keyframe].self, forKey: .scale) ?? []
        x = try c.decodeIfPresent([Keyframe].self, forKey: .x) ?? []
        y = try c.decodeIfPresent([Keyframe].self, forKey: .y) ?? []
        rotation = try c.decodeIfPresent([Keyframe].self, forKey: .rotation) ?? []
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

    /// A setting at a TIMELINE time, with its animation applied.
    public func value(of property: ClipProperty, at time: Time) -> Double {
        let keys = keyframes[property]
        guard !keys.isEmpty else { return staticValue(of: property) }
        // A custom curve can overshoot its keyframes; the setting still stays inside what it can be.
        let v = Keyframe.value(keys, at: sourceTime(at: time), fallback: staticValue(of: property))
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
    }

    /// Changes how a clip setting goes on from its keyframe at a timeline time, keeping its value. Nothing if
    /// there is no keyframe there.
    public mutating func setKeyframeEasing(_ easing: Easing, property: ClipProperty, of clipID: UUID,
                                           at time: Time) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        let clip = tracks[at.track].clips[at.clip]
        let t = clip.sourceTime(at: settings.frameRate.snap(time))
        tracks[at.track].clips[at.clip].keyframes[property]
            .setEasing(easing, at: t, tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.speed))
    }

    /// Removes a clip setting's keyframe at a timeline time, if there is one.
    public mutating func removeKeyframe(_ property: ClipProperty, of clipID: UUID, at time: Time) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        let clip = tracks[at.track].clips[at.clip]
        let t = clip.sourceTime(at: settings.frameRate.snap(time))
        tracks[at.track].clips[at.clip].keyframes[property]
            .remove(at: t, tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
    }

    /// Stops animating a clip setting: it goes back to its plain value.
    public mutating func clearKeyframes(_ property: ClipProperty, of clipID: UUID) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        tracks[at.track].clips[at.clip].keyframes[property] = []
    }
}
