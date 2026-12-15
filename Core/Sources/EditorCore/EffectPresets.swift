import Foundation

/// A ready-made set of effects with their settings, some of them animated from where the preset is put (a hit,
/// a beat): "Hit shake", "Glitch hit", "Velocity punch"… A preset can also slow the clip around that moment
/// (`speedRamp`, on video clips only).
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
    /// A speed ramp put on the clip too (video clips only; others get the effects alone). A slow-mo hit slows
    /// down around where the preset is put.
    public var speedRamp: SpeedRampPreset?

    public init(id: String, name: String, items: [Item], speedRamp: SpeedRampPreset? = nil) {
        self.id = id; self.name = name; self.items = items; self.speedRamp = speedRamp
    }

    private enum CodingKeys: String, CodingKey { case id, name, items, speedRamp }

    // Presets saved before speed ramps open without one.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        items = try c.decode([Item].self, forKey: .items)
        speedRamp = try c.decodeIfPresent(SpeedRampPreset.self, forKey: .speedRamp)
    }

    /// Whether any setting is animated, or the clip slows around a moment (then where the preset is put matters:
    /// the playhead).
    public var isTimed: Bool { items.contains { !$0.keyframes.isEmpty } || speedRamp == .slowMoHit }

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
    ] + gamingPack

    /// Combined presets for gaming clips, after the first ones (`builtIn` holds them all).
    public static let gamingPack: [EffectPreset] = [
        EffectPreset(id: "hitFlashShake", name: "Hit flash + shake", items: [
            Item(.flash, ["rate": 0, "bloom": 0.7], keyframes: ["amount": [Key(.zero, 1.2, .easeOut), Key(s(0.2), 0)]]),
            Item(.cameraShake, ["frequency": 20, "rotation": 2],
                 keyframes: ["amount": [Key(.zero, 45, .easeOut), Key(s(0.3), 0)]]),
        ]),
        EffectPreset(id: "slowMoPunch", name: "Slow-mo punch", items: [
            Item(.zoomPunch, ["rate": 0, "blur": 0.6],
                 keyframes: ["amount": [Key(.zero, 0.3, .easeOut), Key(s(0.5), 0.05, .easeInOut), Key(s(1), 0)]]),
            Item(.flash, ["rate": 0, "bloom": 0.5], keyframes: ["amount": [Key(.zero, 0.6, .easeOut), Key(s(0.25), 0)]]),
        ], speedRamp: .slowMoHit),
        EffectPreset(id: "slowMoCinematic", name: "Slow-mo cinematic", items: [
            Item(.letterbox, ["ratio": 2.39]),
            Item(.vignette, ["intensity": 0.7]),
            Item(.filmGrain, ["amount": 0.12]),
        ], speedRamp: .slowMoHit),
        EffectPreset(id: "cinematicLook", name: "Cinematic look", items: [
            Item(.letterbox, ["ratio": 2.39]),
            Item(.vignette, ["intensity": 0.6, "radius": 1.1]),
            Item(.filmGrain, ["amount": 0.12, "size": 1.2]),
            Item(.sharpen, ["amount": 0.2]),
        ]),
        EffectPreset(id: "retroVhsGlitch", name: "Retro VHS glitch", items: [
            Item(.vhs, ["amount": 0.8, "scanlines": 0.6]),
            Item(.glitch, ["intensity": 0.15, "rate": 6]),
            Item(.rgbSplit, ["amount": 4]),
        ]),
        EffectPreset(id: "glitchTransition", name: "Glitch transition", items: [
            Item(.glitch, ["rate": 24],
                 keyframes: ["intensity": [Key(.zero, 0, .easeIn), Key(s(0.2), 1, .easeOut), Key(s(0.4), 0)]]),
            Item(.rgbSplit, keyframes: ["amount": [Key(.zero, 0, .easeIn), Key(s(0.2), 30, .easeOut), Key(s(0.4), 0)]]),
            Item(.flash, ["rate": 0, "bloom": 0.3],
                 keyframes: ["amount": [Key(.zero, 0, .easeIn), Key(s(0.2), 0.5, .easeOut), Key(s(0.35), 0)]]),
        ]),
        EffectPreset(id: "headshotPop", name: "Headshot pop", items: [
            Item(.zoomPunch, ["rate": 0, "blur": 0.9],
                 keyframes: ["amount": [Key(.zero, 0.5, .easeOut), Key(s(0.25), 0)]]),
            Item(.flash, ["rate": 0, "bloom": 0.8], keyframes: ["amount": [Key(.zero, 1, .easeOut), Key(s(0.15), 0)]]),
            Item(.rgbSplit, keyframes: ["amount": [Key(.zero, 16, .easeOut), Key(s(0.25), 0)]]),
            Item(.cameraShake, ["frequency": 24, "rotation": 2.5],
                 keyframes: ["amount": [Key(.zero, 40, .easeOut), Key(s(0.3), 0)]]),
        ]),
        EffectPreset(id: "dreamGlow", name: "Dream glow", items: [
            Item(.glow, ["intensity": 1, "radius": 40]),
            Item(.vignette, ["intensity": 0.5]),
            Item(.filmGrain, ["amount": 0.1]),
        ]),
        EffectPreset(id: "invertFlash", name: "Invert flash", items: [
            Item(.invert, keyframes: ["amount": [Key(.zero, 1, .hold), Key(s(0.1), 1, .easeOut), Key(s(0.25), 0)]]),
            Item(.cameraShake, ["frequency": 18, "rotation": 2],
                 keyframes: ["amount": [Key(.zero, 30, .easeOut), Key(s(0.3), 0)]]),
        ]),
        EffectPreset(id: "warpSpeed", name: "Warp speed", items: [
            Item(.radialBlur, ["amount": 80]),
            Item(.zoomPunch, ["amount": 0.15, "rate": 0, "blur": 0.7]),
            Item(.lensDistortion, ["amount": 0.3, "zoom": 1.15]),
        ]),
        EffectPreset(id: "dizzyCam", name: "Dizzy cam", items: [
            Item(.cameraShake, ["amount": 40, "frequency": 1.5, "rotation": 6]),
            Item(.directionalBlur, ["radius": 10]),
            Item(.lensDistortion, ["amount": 0.2, "zoom": 1.1]),
        ]),
        EffectPreset(id: "bodycam", name: "Bodycam", items: [
            Item(.lensDistortion, ["amount": 0.6, "zoom": 1.2]),
            Item(.cameraShake, ["amount": 10, "frequency": 6, "rotation": 0.8]),
            Item(.vignette, ["intensity": 0.9]),
            Item(.filmGrain, ["amount": 0.15]),
        ]),
        EffectPreset(id: "retroArcade", name: "Retro arcade", items: [
            Item(.pixelate, ["size": 6]),
            Item(.posterize, ["levels": 8]),
            Item(.vhs, ["amount": 0.2, "scanlines": 0.7, "noise": 0.1]),
        ]),
        EffectPreset(id: "posterPop", name: "Poster pop", items: [
            Item(.posterize, ["levels": 5]),
            Item(.sharpen, ["amount": 0.8]),
            Item(.glow, ["intensity": 0.3, "radius": 15]),
        ]),
        EffectPreset(id: "beatFlash", name: "Beat flash", items: [
            Item(.zoomPunch, ["amount": 0.06, "rate": 2, "decay": 10, "blur": 0.2]),
            Item(.flash, ["amount": 0.3, "rate": 2, "decay": 14, "bloom": 0.3]),
        ]),
        EffectPreset(id: "mirrorSplit", name: "Mirror split", items: [
            Item(.mirror, ["mode": 0]),
            Item(.rgbSplit, ["amount": 6]),
        ]),
        EffectPreset(id: "kaleidoTrip", name: "Kaleido trip", items: [
            Item(.kaleidoscope, ["segments": 8], keyframes: ["angle": [Key(.zero, 0), Key(s(4), 360)]]),
            Item(.glow, ["intensity": 0.5, "radius": 25]),
        ]),
        EffectPreset(id: "dashBlur", name: "Dash blur", items: [
            Item(.directionalBlur, keyframes: ["radius": [Key(.zero, 60, .easeOut), Key(s(0.3), 0)]]),
            Item(.cameraShake, ["frequency": 14, "rotation": 1],
                 keyframes: ["amount": [Key(.zero, 25, .easeOut), Key(s(0.3), 0)]]),
        ]),
        EffectPreset(id: "replayLook", name: "Replay look", items: [
            Item(.vhs, ["amount": 0.25, "scanlines": 0.3, "noise": 0.15]),
            Item(.filmGrain, ["amount": 0.2]),
            Item(.vignette, ["intensity": 0.7]),
        ]),
        EffectPreset(id: "heartbeat", name: "Heartbeat", items: [
            Item(.zoomPunch, ["amount": 0.05, "rate": 1.2, "decay": 6, "blur": 0.2]),
            Item(.vignette, ["intensity": 1.4, "radius": 0.9]),
            Item(.gaussianBlur, ["radius": 2]),
        ]),
        EffectPreset(id: "powerUp", name: "Power up", items: [
            Item(.glow, ["radius": 40], keyframes: ["intensity": [Key(.zero, 0, .easeIn), Key(s(1), 1.5, .easeOut),
                                                                  Key(s(1.5), 0.3)]]),
            Item(.zoomPunch, ["rate": 0, "blur": 0.5],
                 keyframes: ["amount": [Key(.zero, 0, .easeIn), Key(s(1), 0.15, .easeOut), Key(s(1.3), 0)]]),
            Item(.flash, ["rate": 0, "bloom": 0.8],
                 keyframes: ["amount": [Key(s(0.95), 0, .easeIn), Key(s(1), 1.5, .easeOut), Key(s(1.3), 0)]]),
        ]),
        EffectPreset(id: "rgbWobble", name: "RGB wobble", items: [
            Item(.rgbSplit, ["amount": 10], keyframes: ["angle": [Key(.zero, 0), Key(s(2), 360)]]),
            Item(.lensDistortion, ["amount": 0.15, "zoom": 1.05]),
        ]),
        EffectPreset(id: "screenTear", name: "Screen tear", items: [
            Item(.glitch, ["intensity": 0.35, "blockShift": 120, "sliceShift": 200, "colorJitter": 0, "rate": 8]),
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
        // Slowed after the effects are put on: their keyframes are on the media's own time, so they stay on the
        // same moment of the picture as the clip is stretched.
        if let ramp = preset.speedRamp, mediaItem(clip.mediaID)?.kind == .video {
            return try transact { p in
                p.tracks[at.track].clips[at.clip].effects.append(contentsOf: made)
                try p.applySpeedRampPreset(ramp, to: clipID, at: start)
                return made
            }
        }
        tracks[at.track].clips[at.clip].effects.append(contentsOf: made)
        return made
    }
}
