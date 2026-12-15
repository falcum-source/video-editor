import Foundation

/// A ready-made set of effects with their settings, some of them animated from where the preset is put (a hit,
/// a beat): "Hit shake", "Glitch hit", "Velocity punch"…
public struct EffectPreset: Identifiable, Hashable, Codable, Sendable {
    /// A keyframe of a preset setting, `offset` after the moment the preset is put at.
    public struct Key: Hashable, Codable, Sendable {
        public var offset: Time
        public var value: Double
        public var easing: Easing
        public init(_ offset: Time, _ value: Double, _ easing: Easing = .linear) {
            self.offset = offset; self.value = value; self.easing = easing
        }
    }

    /// One effect of the preset: settings not named keep their defaults.
    public struct Item: Hashable, Codable, Sendable {
        public var kind: EffectKind
        public var values: [String: Double]
        public var keyframes: [String: [Key]]
        public init(_ kind: EffectKind, _ values: [String: Double] = [:], keyframes: [String: [Key]] = [:]) {
            self.kind = kind; self.values = values; self.keyframes = keyframes
        }
    }

    public var id: String
    public var name: String
    public var items: [Item]
    public init(id: String, name: String, items: [Item]) { self.id = id; self.name = name; self.items = items }

    /// Whether any setting is animated (then where the preset is put matters: the playhead).
    public var isTimed: Bool { items.contains { !$0.keyframes.isEmpty } }

    private static func s(_ seconds: Double) -> Time { Time(seconds: seconds) }

    /// The presets that come with the app, in the order to offer them.
    public static let builtIn: [EffectPreset] = [
        EffectPreset(id: "hitShake", name: "Hit shake", items: [
            Item(.cameraShake, ["frequency": 18, "rotation": 3],
                 keyframes: ["amount": [Key(.zero, 60, .easeOut), Key(s(0.35), 0)]]),
        ]),
        EffectPreset(id: "glitchHit", name: "Glitch hit", items: [
            Item(.glitch, ["rate": 20],
                 keyframes: ["intensity": [Key(.zero, 1, .easeIn), Key(s(0.3), 0)]]),
            Item(.rgbSplit, keyframes: ["amount": [Key(.zero, 24, .easeOut), Key(s(0.3), 0)]]),
        ]),
        EffectPreset(id: "velocityPunch", name: "Velocity punch", items: [
            Item(.zoomPunch, ["rate": 0, "blur": 0.8],
                 keyframes: ["amount": [Key(.zero, 0.35, .easeOut), Key(s(0.4), 0)]]),
            Item(.flash, ["rate": 0, "bloom": 0.6],
                 keyframes: ["amount": [Key(.zero, 0.8, .easeOut), Key(s(0.2), 0)]]),
        ]),
        EffectPreset(id: "flashHit", name: "Flash hit", items: [
            Item(.flash, ["rate": 0, "bloom": 0.8],
                 keyframes: ["amount": [Key(.zero, 1.5, .easeOut), Key(s(0.25), 0)]]),
        ]),
        EffectPreset(id: "beatPulse", name: "Beat pulse", items: [
            Item(.zoomPunch, ["amount": 0.08, "rate": 2, "decay": 10, "blur": 0.3]),
        ]),
        EffectPreset(id: "cinematicBars", name: "Cinematic bars", items: [
            Item(.letterbox, ["ratio": 2.39]),
        ]),
        EffectPreset(id: "vhsTape", name: "VHS tape", items: [
            Item(.vhs),
            Item(.filmGrain, ["amount": 0.2]),
        ]),
        EffectPreset(id: "fisheyeCam", name: "Fisheye cam", items: [
            Item(.lensDistortion, ["amount": 0.5, "zoom": 1.15]),
            Item(.vignette, ["intensity": 0.6]),
        ]),
        EffectPreset(id: "neonCutout", name: "Neon cut-out", items: [
            Item(.removeBackground, ["background": 1, "blur": 40]),
            Item(.outlineGlow, ["width": 5, "glow": 30, "hue": 300]),
        ]),
    ]

    public static func builtIn(_ id: String) -> EffectPreset? { builtIn.first { $0.id == id } }
}

extension Project {
    /// Adds a preset's effects after the clip's own. Animated settings get their keyframes from `time` (a
    /// timeline time; one outside the clip counts as the clip's nearest end), on the project's frames; keyframes
    /// that would fall past the clip's end are left out, the last one kept at the end. Values are kept in range.
    @discardableResult
    public mutating func applyEffectPreset(_ preset: EffectPreset, to clipID: UUID, at time: Time) throws -> [Effect] {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard tracks[at.track].kind == .video else { throw EditError.wrongTrackKind }
        guard !preset.items.isEmpty, !preset.items.contains(where: { $0.kind == .unsupported }) else {
            throw EditError.outOfRange
        }
        let clip = tracks[at.track].clips[at.clip]
        let rate = settings.frameRate
        let start = rate.snap(time).clamped(clip.start, clip.end)
        let tolerance = Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed)
        var made: [Effect] = []
        for item in preset.items {
            var effect = Effect(kind: item.kind)
            for (key, value) in item.values {
                guard let p = item.kind.parameter(key), value.isFinite else { continue }
                effect.parameters[key] = Animatable(value: p.clamp(value))
            }
            for (key, keys) in item.keyframes {
                guard let p = item.kind.parameter(key), !keys.isEmpty else { continue }
                var animatable = effect.parameters[key] ?? Animatable(value: p.defaultValue)
                var list: [Keyframe] = []
                for k in keys.sorted(by: { $0.offset < $1.offset }) where k.value.isFinite {
                    let t = rate.snap(start + max(.zero, k.offset))
                    let placed = min(t, clip.end)
                    list.set(at: clip.sourceTime(at: placed), value: p.clamp(k.value), easing: k.easing.normalized,
                             tolerance: tolerance)
                    if t >= clip.end { break }
                }
                guard !list.isEmpty else { continue }
                animatable.keyframes = list
                animatable.value = list[0].value
                effect.parameters[key] = animatable
            }
            made.append(effect)
        }
        tracks[at.track].clips[at.clip].effects.append(contentsOf: made)
        return made
    }
}
