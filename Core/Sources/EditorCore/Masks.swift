import Foundation

// MARK: - Blend modes

/// How a clip's picture is mixed with what is under it (the tracks below). `normal` lays it over.
public enum BlendMode: String, Codable, CaseIterable, Sendable {
    case normal, multiply, screen, overlay, softLight, hardLight, darken, lighten, colorDodge, colorBurn
    case difference, exclusion, add, hue, saturation, color, luminosity

    public var title: String {
        switch self {
        case .normal: return "Normal"
        case .multiply: return "Multiply"
        case .screen: return "Screen"
        case .overlay: return "Overlay"
        case .softLight: return "Soft light"
        case .hardLight: return "Hard light"
        case .darken: return "Darken"
        case .lighten: return "Lighten"
        case .colorDodge: return "Colour dodge"
        case .colorBurn: return "Colour burn"
        case .difference: return "Difference"
        case .exclusion: return "Exclusion"
        case .add: return "Add"
        case .hue: return "Hue"
        case .saturation: return "Saturation"
        case .color: return "Colour"
        case .luminosity: return "Luminosity"
        }
    }
}

// MARK: - Masks

public enum MaskShape: String, Codable, CaseIterable, Sendable {
    case rectangle, ellipse

    public var title: String {
        switch self {
        case .rectangle: return "Rectangle"
        case .ellipse: return "Ellipse"
        }
    }
}

/// The numbers of a mask that can be animated, as keys for the mask edits and keyframes.
public enum MaskParameter: String, CaseIterable, Sendable {
    case centerX, centerY, width, height, rotation, feather, roundness, opacity

    public var title: String {
        switch self {
        case .centerX: return "Position X"
        case .centerY: return "Position Y"
        case .width: return "Width"
        case .height: return "Height"
        case .rotation: return "Rotation"
        case .feather: return "Feather"
        case .roundness: return "Roundness"
        case .opacity: return "Opacity"
        }
    }

    /// The values it can hold.
    public var range: ClosedRange<Double> {
        switch self {
        case .centerX, .centerY: return -2...2
        case .width, .height: return 0...4
        case .rotation: return -36_000...36_000
        case .feather: return 0...500
        case .roundness, .opacity: return 0...1
        }
    }

    public var defaultValue: Double {
        switch self {
        case .centerX, .centerY, .rotation, .roundness: return 0
        case .width, .height: return 0.5
        case .feather: return 20
        case .opacity: return 1
        }
    }

    /// "px" (pixels at a 1080-high frame, like effects), "°", or "" for a plain number.
    public var unit: String {
        switch self {
        case .feather: return "px"
        case .rotation: return "°"
        default: return ""
        }
    }

    func clamp(_ value: Double) -> Double { min(max(value, range.lowerBound), range.upperBound) }
}

/// A shape that cuts out part of a clip's picture. It is in the clip's OWN picture (before the clip's transform), so
/// it moves, grows and turns with the clip:
/// - `centerX`, `centerY`: from the picture's centre, in picture widths and heights (like `ClipTransform.x/y`; y
///   points down).
/// - `width`, `height`: the shape's size in picture widths and heights (1 = the whole picture).
/// - `rotation`: degrees, clockwise, around the shape's centre.
/// - `feather`: how soft the edge is, in pixels at a 1080-high frame (scaled like effect sizes); the softening is
///   centred on the edge.
/// - `roundness`: a rectangle's corners, 0 square … 1 as round as its shorter side allows.
/// - `opacity`: how strongly the mask counts.
///
/// A clip's masks combine: what any non-inverted mask covers shows (the brightest of them wins); then every inverted
/// mask cuts a hole where it covers. With only inverted masks, the whole picture shows apart from their holes. No
/// masks: the whole picture shows. `Mask.combine` is that rule.
///
/// The animatable numbers are `Animatable`s, keyframed in the clip's source time like effect settings.
public struct Mask: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var shape: MaskShape
    public var inverted: Bool
    public var centerX: Animatable
    public var centerY: Animatable
    public var width: Animatable
    public var height: Animatable
    public var rotation: Animatable
    public var feather: Animatable
    public var roundness: Animatable
    public var opacity: Animatable
    /// Cut (an ordinary mask), or blur / pixelate inside it (Tracking.swift); `amount` is their size.
    public var mode: MaskMode = .cut
    public var amount: Double = Mask.defaultAmount

    /// Every number at its default: a shape half the picture's size in the middle.
    public init(id: UUID = UUID(), shape: MaskShape, inverted: Bool = false) {
        self.id = id; self.shape = shape; self.inverted = inverted
        func d(_ p: MaskParameter) -> Animatable { Animatable(value: p.defaultValue) }
        centerX = d(.centerX); centerY = d(.centerY); width = d(.width); height = d(.height)
        rotation = d(.rotation); feather = d(.feather); roundness = d(.roundness); opacity = d(.opacity)
    }

    public subscript(_ parameter: MaskParameter) -> Animatable {
        get {
            switch parameter {
            case .centerX: return centerX
            case .centerY: return centerY
            case .width: return width
            case .height: return height
            case .rotation: return rotation
            case .feather: return feather
            case .roundness: return roundness
            case .opacity: return opacity
            }
        }
        set {
            switch parameter {
            case .centerX: centerX = newValue
            case .centerY: centerY = newValue
            case .width: width = newValue
            case .height: height = newValue
            case .rotation: rotation = newValue
            case .feather: feather = newValue
            case .roundness: roundness = newValue
            case .opacity: opacity = newValue
            }
        }
    }

    /// A number at a SOURCE time (`clip.sourceTime(at:)`), inside its range; the default when not a number.
    public func value(_ parameter: MaskParameter, at sourceTime: Time) -> Double {
        let v = self[parameter].value(at: sourceTime)
        return v.isFinite ? parameter.clamp(v) : parameter.defaultValue
    }

    public var isAnimated: Bool { MaskParameter.allCases.contains { self[$0].isAnimated } }

    /// How much of the mask covers a point of the picture, 0…1 (opacity included, `inverted` not), at a source time.
    /// `x`, `y` are in the picture's pixels from its top-left corner (y down); `featherScale` turns the feather's
    /// 1080-frame pixels into the picture's. The compositor's kernel (maskShape in EffectKernels.metal) does the same.
    public func coverage(x: Double, y: Double, pictureWidth: Double, pictureHeight: Double, featherScale: Double = 1,
                         at sourceTime: Time) -> Double {
        let cx = pictureWidth * (0.5 + value(.centerX, at: sourceTime))
        let cy = pictureHeight * (0.5 + value(.centerY, at: sourceTime))
        let hx = pictureWidth * value(.width, at: sourceTime) / 2
        let hy = pictureHeight * value(.height, at: sourceTime) / 2
        let angle = value(.rotation, at: sourceTime) * .pi / 180
        // Into the shape's own axes: undo its clockwise turn (y points down here, so clockwise is a positive angle).
        let dx = x - cx, dy = y - cy
        let lx = dx * cos(angle) + dy * sin(angle)
        let ly = -dx * sin(angle) + dy * cos(angle)
        let distance = Mask.signedDistance(shape: shape, x: lx, y: ly, halfWidth: hx, halfHeight: hy,
                                           roundness: value(.roundness, at: sourceTime))
        let soft = max(1, value(.feather, at: sourceTime) * featherScale)
        return Mask.edge(distance, softness: soft) * value(.opacity, at: sourceTime)
    }

    /// How far a point (in the shape's own axes, from its centre) is outside the shape's edge (negative inside).
    static func signedDistance(shape: MaskShape, x: Double, y: Double, halfWidth hx: Double, halfHeight hy: Double,
                               roundness: Double) -> Double {
        guard hx > 0, hy > 0 else { return .infinity }
        switch shape {
        case .rectangle:
            let r = roundness * min(hx, hy)
            let qx = abs(x) - (hx - r), qy = abs(y) - (hy - r)
            return hypot(max(qx, 0), max(qy, 0)) + min(max(qx, qy), 0) - r
        case .ellipse:
            // A close estimate of the distance to an ellipse's edge.
            let k0 = hypot(x / hx, y / hy)
            let k1 = hypot(x / (hx * hx), y / (hy * hy))
            guard k1 > 0 else { return -min(hx, hy) }
            return k0 * (k0 - 1) / k1
        }
    }

    /// 1 well inside, 0 well outside, a smooth step `softness` wide centred on the edge.
    static func edge(_ distance: Double, softness: Double) -> Double {
        let t = min(max((distance + softness / 2) / softness, 0), 1)
        return 1 - t * t * (3 - 2 * t)
    }

    /// The picture's share that shows where masks cover a point by these amounts (`coverage`), with the rule in the
    /// type's description.
    public static func combine(_ coverages: [(inverted: Bool, coverage: Double)]) -> Double {
        let shown = coverages.filter { !$0.inverted }
        var alpha = shown.isEmpty ? 1 : shown.map(\.coverage).max() ?? 1
        for hole in coverages where hole.inverted { alpha *= 1 - hole.coverage }
        return min(max(alpha, 0), 1)
    }

    private enum CodingKeys: String, CodingKey {
        case id, shape, inverted, centerX, centerY, width, height, rotation, feather, roundness, opacity
        case mode, amount
    }

    // A number added to masks later opens at its default.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        shape = try c.decode(MaskShape.self, forKey: .shape)
        inverted = try c.decodeIfPresent(Bool.self, forKey: .inverted) ?? false
        func d(_ key: CodingKeys, _ p: MaskParameter) throws -> Animatable {
            try c.decodeIfPresent(Animatable.self, forKey: key) ?? Animatable(value: p.defaultValue)
        }
        centerX = try d(.centerX, .centerX); centerY = try d(.centerY, .centerY)
        width = try d(.width, .width); height = try d(.height, .height)
        rotation = try d(.rotation, .rotation); feather = try d(.feather, .feather)
        roundness = try d(.roundness, .roundness); opacity = try d(.opacity, .opacity)
        mode = try c.decodeIfPresent(MaskMode.self, forKey: .mode) ?? .cut
        amount = try c.decodeIfPresent(Double.self, forKey: .amount) ?? Mask.defaultAmount
    }

    /// Every number finite and inside its range (keyframes too), for `updateMask`.
    func clamped(keeping old: Mask) -> Mask {
        var out = self
        out.id = old.id
        for p in MaskParameter.allCases {
            var a = out[p]
            a.value = a.value.isFinite ? p.clamp(a.value) : old[p].value
            // Keyframes go through the keyframe edits; a change here can't break their order.
            a.keyframes = old[p].keyframes
            out[p] = a
        }
        out.amount = amount.isFinite ? min(max(amount, Mask.amountRange.lowerBound), Mask.amountRange.upperBound) : old.amount
        return out
    }
}

extension Clip {
    /// New ids for its masks, for a copy of a clip.
    mutating func renewMaskIDs() {
        for i in masks.indices { masks[i].id = UUID() }
    }
}

// MARK: - Edits

extension Project {
    func locatedMask(_ maskID: UUID, in clipID: UUID) throws -> (track: Int, clip: Int, mask: Int) {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard let m = tracks[at.track].clips[at.clip].masks.firstIndex(where: { $0.id == maskID }) else {
            throw EditError.noSuchMask
        }
        return (at.track, at.clip, m)
    }

    /// How a clip's picture mixes with the tracks under it. Only for clips that show a picture.
    public mutating func setBlendMode(_ mode: BlendMode, of clipID: UUID) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard tracks[at.track].kind == .video else { throw EditError.wrongTrackKind }
        tracks[at.track].clips[at.clip].blendMode = mode
    }

    /// Adds a mask at its defaults after the clip's other masks. Only for clips that show a picture.
    @discardableResult
    public mutating func addMask(_ shape: MaskShape, to clipID: UUID) throws -> Mask {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard tracks[at.track].kind == .video else { throw EditError.wrongTrackKind }
        let mask = Mask(shape: shape)
        tracks[at.track].clips[at.clip].masks.append(mask)
        return mask
    }

    public mutating func removeMask(_ maskID: UUID, from clipID: UUID) throws {
        let at = try locatedMask(maskID, in: clipID)
        tracks[at.track].clips[at.clip].masks.remove(at: at.mask)
    }

    /// Changes a mask's shape, `inverted` and plain (not keyframed) numbers. Numbers are kept inside their ranges;
    /// its id and keyframes can't be changed this way (keyframes: `setMaskKeyframe`, `setMaskParameter`).
    public mutating func updateMask(_ maskID: UUID, in clipID: UUID, _ change: (inout Mask) -> Void) throws {
        let at = try locatedMask(maskID, in: clipID)
        let old = tracks[at.track].clips[at.clip].masks[at.mask]
        var mask = old
        change(&mask)
        tracks[at.track].clips[at.clip].masks[at.mask] = mask.clamped(keeping: old)
    }

    /// Without keyframes: sets the number (`time` is not needed). With keyframes: sets (adds or replaces) the
    /// keyframe at `time` (timeline time), which must then be given and inside the clip. Kept inside the range.
    public mutating func setMaskParameter(_ parameter: MaskParameter, of maskID: UUID, in clipID: UUID,
                                          to value: Double, at time: Time?) throws {
        let at = try locatedMask(maskID, in: clipID)
        guard value.isFinite else { throw EditError.outOfRange }
        let clip = tracks[at.track].clips[at.clip]
        var animatable = clip.masks[at.mask][parameter]
        if animatable.keyframes.isEmpty {
            animatable.value = parameter.clamp(value)
        } else {
            guard let time else { throw EditError.outOfRange }
            animatable.keyframes.set(at: try keyframeTime(clip, time), value: parameter.clamp(value), easing: nil,
                                     tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        }
        tracks[at.track].clips[at.clip].masks[at.mask][parameter] = animatable
    }

    /// Sets (adds or replaces) a keyframe of a mask's number at a timeline time inside the clip, which starts
    /// animating it. The value is kept inside the range.
    public mutating func setMaskKeyframe(_ parameter: MaskParameter, of maskID: UUID, in clipID: UUID, at time: Time,
                                         value: Double, easing: Easing = .linear) throws {
        let at = try locatedMask(maskID, in: clipID)
        guard value.isFinite else { throw EditError.outOfRange }
        let clip = tracks[at.track].clips[at.clip]
        let t = try keyframeTime(clip, time)
        tracks[at.track].clips[at.clip].masks[at.mask][parameter].keyframes
            .set(at: t, value: parameter.clamp(value), easing: easing,
                 tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
    }

    /// Changes how a mask's number goes on from its keyframe at a timeline time, keeping its value. Nothing happens
    /// when there is no keyframe there.
    public mutating func setMaskKeyframeEasing(_ easing: Easing, _ parameter: MaskParameter, of maskID: UUID,
                                               in clipID: UUID, at time: Time) throws {
        let at = try locatedMask(maskID, in: clipID)
        let clip = tracks[at.track].clips[at.clip]
        let t = clip.sourceTime(at: settings.frameRate.snap(time))
        tracks[at.track].clips[at.clip].masks[at.mask][parameter].keyframes
            .setEasing(easing, at: t, tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
    }

    /// Removes a mask number's keyframe at a timeline time, if there is one. The last one going stops the animation
    /// at its value.
    public mutating func removeMaskKeyframe(_ parameter: MaskParameter, of maskID: UUID, in clipID: UUID,
                                            at time: Time) throws {
        let at = try locatedMask(maskID, in: clipID)
        let clip = tracks[at.track].clips[at.clip]
        var animatable = clip.masks[at.mask][parameter]
        let t = clip.sourceTime(at: settings.frameRate.snap(time))
        let last = animatable.keyframes.count == 1 ? animatable.keyframes[0].value : nil
        animatable.keyframes.remove(at: t, tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        if animatable.keyframes.isEmpty, let last { animatable.value = last }
        tracks[at.track].clips[at.clip].masks[at.mask][parameter] = animatable
    }

    /// Stops animating a mask's number: it goes back to its plain value.
    public mutating func clearMaskKeyframes(_ parameter: MaskParameter, of maskID: UUID, in clipID: UUID) throws {
        let at = try locatedMask(maskID, in: clipID)
        tracks[at.track].clips[at.clip].masks[at.mask][parameter].keyframes = []
    }

    /// What is wrong with a clip's blend mode and masks, for `problems()`.
    func maskProblems(_ clip: Clip, on track: Track, seen: inout Set<UUID>) -> [String] {
        var out: [String] = []
        if track.kind == .audio, !clip.masks.isEmpty { out.append("masks on a sound clip on \(track.name)") }
        if track.kind == .audio, clip.blendMode != .normal { out.append("blend mode on a sound clip on \(track.name)") }
        for mask in clip.masks {
            if !seen.insert(mask.id).inserted { out.append("mask id used twice") }
            for p in MaskParameter.allCases {
                let a = mask[p]
                if !a.value.isFinite || !p.range.contains(a.value) || !a.keyframes.isSound(in: p.range) {
                    out.append("mask \(p.rawValue) out of range or keyframes out of order on \(track.name)")
                }
            }
        }
        return out
    }
}
