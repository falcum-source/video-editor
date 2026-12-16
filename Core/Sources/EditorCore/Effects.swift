import Foundation

/// One setting of an effect: its key in `Effect.parameters`, its name to show, the values it takes.
public struct EffectParameter: Hashable, Sendable {
    public let key: String
    public let title: String
    public let range: ClosedRange<Double>
    public let defaultValue: Double
    /// "px" (pixels at a 1080-high frame), "°", or "" for a plain number.
    public let unit: String

    public init(key: String, title: String, range: ClosedRange<Double>, defaultValue: Double, unit: String = "") {
        self.key = key; self.title = title; self.range = range; self.defaultValue = defaultValue; self.unit = unit
    }

    func clamp(_ value: Double) -> Double { min(max(value, range.lowerBound), range.upperBound) }
}

public enum EffectKind: String, Codable, CaseIterable, Sendable {
    case motionBlur, gaussianBlur, directionalBlur, sharpen, vignette, glow, chromaKey, filmGrain, pixelate
    /// A very wide glow from the bright parts, built in linear light from many blurred sizes (RadiantGlow.swift).
    case radiantGlow
    // Gaming and short-form effects (their names and settings: GamingEffects.swift).
    case cameraShake, rgbSplit, glitch, zoomPunch, flash, vhs, radialBlur, mirror, kaleidoscope, outlineGlow
    case lensDistortion, posterize, invert, letterbox, crop
    /// Cuts people (or any subject) out of the picture (BackgroundRemoval.swift).
    case removeBackground
    /// An effect this version doesn't know (saved by a newer one). It changes nothing and is kept as it was saved;
    /// never offered (`allCases` leaves it out) and can't be added.
    case unsupported

    /// Every effect that can be added, in the order to offer them (without `unsupported`).
    public static let allCases: [EffectKind] = [
        .motionBlur, .gaussianBlur, .directionalBlur, .sharpen, .vignette, .glow, .radiantGlow, .chromaKey, .filmGrain,
        .pixelate, .cameraShake, .rgbSplit, .glitch, .zoomPunch, .flash, .vhs, .radialBlur, .mirror, .kaleidoscope,
        .outlineGlow, .lensDistortion, .posterize, .invert, .letterbox, .crop, .removeBackground,
    ]

    // A name this version doesn't know opens as `unsupported` instead of making the whole project unreadable.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = EffectKind(rawValue: raw) ?? .unsupported
    }

    public var title: String {
        switch self {
        case .motionBlur: return "Motion blur"
        case .gaussianBlur: return "Blur"
        case .directionalBlur: return "Directional blur"
        case .sharpen: return "Sharpen"
        case .vignette: return "Vignette"
        case .glow: return "Glow"
        case .radiantGlow: return "Radiant glow"
        case .chromaKey: return "Chroma key"
        case .filmGrain: return "Film grain"
        case .pixelate: return "Pixelate"
        default: return gamingTitle ?? "Effect from a newer version"
        }
    }

    public var parameters: [EffectParameter] {
        typealias P = EffectParameter
        switch self {
        case .motionBlur:
            // Quality: 1 the clip's own movement only, 2 also movement in the picture at 1/4 size, 3 at 1/2 size.
            return [P(key: "shutterAngle", title: "Shutter angle", range: 0...720, defaultValue: 180, unit: "°"),
                    P(key: "quality", title: "Quality", range: 1...3, defaultValue: 2)]
        case .gaussianBlur:
            return [P(key: "radius", title: "Radius", range: 0...100, defaultValue: 10, unit: "px")]
        case .directionalBlur:
            return [P(key: "radius", title: "Radius", range: 0...200, defaultValue: 20, unit: "px"),
                    P(key: "angle", title: "Angle", range: 0...360, defaultValue: 0, unit: "°")]
        case .sharpen:
            return [P(key: "amount", title: "Amount", range: 0...2, defaultValue: 0.4)]
        case .vignette:
            return [P(key: "intensity", title: "Intensity", range: 0...2, defaultValue: 0.8),
                    P(key: "radius", title: "Radius", range: 0...2, defaultValue: 1)]
        case .glow:
            return [P(key: "intensity", title: "Intensity", range: 0...2, defaultValue: 0.6),
                    P(key: "radius", title: "Radius", range: 0...100, defaultValue: 20, unit: "px")]
        case .radiantGlow:
            return radiantGlowParameters
        case .chromaKey:
            // Hue 120 is green, 240 blue.
            return [P(key: "hue", title: "Key colour", range: 0...360, defaultValue: 120, unit: "°"),
                    P(key: "tolerance", title: "Tolerance", range: 0...1, defaultValue: 0.25),
                    P(key: "softness", title: "Softness", range: 0...1, defaultValue: 0.1),
                    P(key: "spill", title: "Spill", range: 0...1, defaultValue: 0.5)]
        case .filmGrain:
            return [P(key: "amount", title: "Amount", range: 0...1, defaultValue: 0.3),
                    P(key: "size", title: "Size", range: 0.5...4, defaultValue: 1)]
        case .pixelate:
            return [P(key: "size", title: "Size", range: 1...200, defaultValue: 20, unit: "px")]
        default:
            return gamingParameters ?? []
        }
    }

    public func parameter(_ key: String) -> EffectParameter? { parameters.first { $0.key == key } }
}

/// An effect on a clip's picture. A clip's effects are applied in order, before its transform.
public struct Effect: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var kind: EffectKind
    public var enabled: Bool
    /// Every key of `kind.parameters`, nothing else.
    public var parameters: [String: Animatable]
    /// For an `unsupported` effect: the kind's name as saved, written back unchanged (with its settings) so a newer
    /// version finds it again.
    public private(set) var savedKind: String? = nil

    /// All settings at their defaults.
    public init(id: UUID = UUID(), kind: EffectKind) {
        self.id = id; self.kind = kind; enabled = true
        parameters = Dictionary(uniqueKeysWithValues: kind.parameters.map { ($0.key, Animatable(value: $0.defaultValue)) })
    }

    /// A setting at a SOURCE time (`clip.sourceTime(at:)`), inside its range; the default when missing.
    public func value(_ key: String, at sourceTime: Time) -> Double {
        guard let p = kind.parameter(key) else { return 0 }
        guard let v = parameters[key]?.value(at: sourceTime), v.isFinite else { return p.defaultValue }
        return p.clamp(v)
    }

    private enum CodingKeys: String, CodingKey { case id, kind, enabled, parameters }

    // A setting added to an effect later opens at its default; one no longer used is dropped.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        let raw = try c.decode(String.self, forKey: .kind)
        kind = EffectKind(rawValue: raw) ?? .unsupported
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        if kind == .unsupported {
            // Kept as saved (settings whose values don't decode are left out): nothing reads them here.
            savedKind = raw
            parameters = (try? c.decodeIfPresent([String: Animatable].self, forKey: .parameters)) ?? [:]
            return
        }
        let saved = try c.decodeIfPresent([String: Animatable].self, forKey: .parameters) ?? [:]
        parameters = Dictionary(uniqueKeysWithValues: kind.parameters.map { ($0.key, saved[$0.key] ?? Animatable(value: $0.defaultValue)) })
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind == .unsupported ? (savedKind ?? kind.rawValue) : kind.rawValue, forKey: .kind)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(parameters, forKey: .parameters)
    }
}

extension Clip {
    /// New ids for its effects (and masks), for a copy of a clip.
    mutating func renewEffectIDs() {
        for i in effects.indices { effects[i].id = UUID() }
        renewMaskIDs()
        for i in audioEffects.indices { audioEffects[i].id = UUID() }
    }
}

extension Project {
    func locatedEffect(_ effectID: UUID, in clipID: UUID) throws -> (track: Int, clip: Int, effect: Int) {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard let e = tracks[at.track].clips[at.clip].effects.firstIndex(where: { $0.id == effectID }) else {
            throw EditError.noSuchEffect
        }
        return (at.track, at.clip, e)
    }

    // MARK: Effects

    /// Adds an effect at its defaults after the clip's other effects. Only for clips that show a picture.
    @discardableResult
    public mutating func addEffect(_ kind: EffectKind, to clipID: UUID) throws -> Effect {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard tracks[at.track].kind == .video else { throw EditError.wrongTrackKind }
        guard kind != .unsupported else { throw EditError.outOfRange }
        let effect = Effect(kind: kind)
        tracks[at.track].clips[at.clip].effects.append(effect)
        return effect
    }

    public mutating func removeEffect(_ effectID: UUID, from clipID: UUID) throws {
        let at = try locatedEffect(effectID, in: clipID)
        tracks[at.track].clips[at.clip].effects.remove(at: at.effect)
    }

    /// Puts an effect at another place in the clip's order (kept inside the list).
    public mutating func moveEffect(_ effectID: UUID, in clipID: UUID, to index: Int) throws {
        let at = try locatedEffect(effectID, in: clipID)
        var effects = tracks[at.track].clips[at.clip].effects
        let effect = effects.remove(at: at.effect)
        effects.insert(effect, at: min(max(index, 0), effects.count))
        tracks[at.track].clips[at.clip].effects = effects
    }

    public mutating func setEffectEnabled(_ effectID: UUID, in clipID: UUID, _ enabled: Bool) throws {
        let at = try locatedEffect(effectID, in: clipID)
        tracks[at.track].clips[at.clip].effects[at.effect].enabled = enabled
    }

    /// Without keyframes: sets the value (`time` is not needed). With keyframes: sets (adds or replaces) the
    /// keyframe at `time` (timeline time), which must then be given and inside the clip. Kept inside the range.
    public mutating func setEffectParameter(_ key: String, of effectID: UUID, in clipID: UUID, to value: Double,
                                            at time: Time?) throws {
        let at = try locatedEffect(effectID, in: clipID)
        let clip = tracks[at.track].clips[at.clip]
        guard let parameter = clip.effects[at.effect].kind.parameter(key), value.isFinite else {
            throw EditError.outOfRange
        }
        let v = parameter.clamp(value)
        var animatable = clip.effects[at.effect].parameters[key] ?? Animatable(value: parameter.defaultValue)
        if animatable.keyframes.isEmpty {
            animatable.value = v
        } else {
            guard let time else { throw EditError.outOfRange }
            animatable.keyframes.set(at: try keyframeTime(clip, time), value: v, easing: nil,
                                     tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        }
        tracks[at.track].clips[at.clip].effects[at.effect].parameters[key] = animatable
    }

    /// Turns animation of an effect setting on (a first keyframe at `time` with its value now) or off (it keeps
    /// the value it has at `time`).
    public mutating func setKeyframing(_ on: Bool, parameter key: String, of effectID: UUID, in clipID: UUID,
                                       at time: Time) throws {
        let at = try locatedEffect(effectID, in: clipID)
        let clip = tracks[at.track].clips[at.clip]
        let effect = clip.effects[at.effect]
        guard let parameter = effect.kind.parameter(key) else { throw EditError.outOfRange }
        var animatable = effect.parameters[key] ?? Animatable(value: parameter.defaultValue)
        guard on != animatable.isAnimated else { return }
        if on {
            animatable.keyframes = [Keyframe(time: try keyframeTime(clip, time), value: parameter.clamp(animatable.value))]
        } else {
            // Turning it off works anywhere: a time outside the clip counts as its nearest end.
            let t = settings.frameRate.snap(time).clamped(clip.start, clip.end)
            animatable.value = effect.value(key, at: clip.sourceTime(at: t))
            animatable.keyframes = []
        }
        tracks[at.track].clips[at.clip].effects[at.effect].parameters[key] = animatable
    }

    /// Changes how an effect setting goes on from its keyframe at a timeline time (if there is one there).
    public mutating func setEffectKeyframeEasing(_ easing: Easing, parameter key: String, of effectID: UUID,
                                                 in clipID: UUID, at time: Time) throws {
        let at = try locatedEffect(effectID, in: clipID)
        let clip = tracks[at.track].clips[at.clip]
        guard var animatable = clip.effects[at.effect].parameters[key] else { throw EditError.outOfRange }
        let t = clip.sourceTime(at: settings.frameRate.snap(time))
        guard animatable.keyframes.setEasing(easing, at: t,
                                             tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        else { return }
        tracks[at.track].clips[at.clip].effects[at.effect].parameters[key] = animatable
    }

    /// Removes an effect setting's keyframe at a timeline time, if there is one. The last one going turns
    /// animation off at its value.
    public mutating func removeEffectKeyframe(parameter key: String, of effectID: UUID, in clipID: UUID,
                                              at time: Time) throws {
        let at = try locatedEffect(effectID, in: clipID)
        let clip = tracks[at.track].clips[at.clip]
        guard var animatable = clip.effects[at.effect].parameters[key] else { throw EditError.outOfRange }
        let t = clip.sourceTime(at: settings.frameRate.snap(time))
        let last = animatable.keyframes.count == 1 ? animatable.keyframes[0].value : nil
        animatable.keyframes.remove(at: t, tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        if animatable.keyframes.isEmpty, let last { animatable.value = last }
        tracks[at.track].clips[at.clip].effects[at.effect].parameters[key] = animatable
    }
}

extension Project {
    /// What is wrong with a clip's effects and keyframes, for `problems()`.
    func effectProblems(_ clip: Clip, on track: Track, seen: inout Set<UUID>) -> [String] {
        var out: [String] = []
        if track.kind == .audio, !clip.effects.isEmpty { out.append("effects on a sound clip on \(track.name)") }
        for effect in clip.effects {
            if !seen.insert(effect.id).inserted { out.append("effect id used twice") }
            // Kept as a newer version saved it; its settings are that version's business.
            if effect.kind == .unsupported { continue }
            if Set(effect.parameters.keys) != Set(effect.kind.parameters.map(\.key)) {
                out.append("effect \(effect.kind.rawValue) with the wrong settings on \(track.name)")
            }
            for p in effect.kind.parameters {
                guard let a = effect.parameters[p.key] else { continue }
                if !a.value.isFinite || !p.range.contains(a.value) || !a.keyframes.isSound(in: p.range) {
                    out.append("effect setting \(p.key) out of range or keyframes out of order on \(track.name)")
                }
            }
        }
        for property in ClipProperty.allCases {
            let keyframes = clip.keyframes[property]
            if !keyframes.isSound(in: property.range) { out.append("\(property.rawValue) keyframes out of order or range on \(track.name)") }
            if track.kind == .audio, property.isPicture, !keyframes.isEmpty { out.append("picture keyframes on a sound clip on \(track.name)") }
        }
        return out
    }
}
