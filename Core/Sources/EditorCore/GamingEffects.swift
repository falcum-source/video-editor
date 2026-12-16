import Foundation

// Effects for gaming clips and short edits: shakes, glitches, punches, flashes, cut-outs. Their names and settings;
// the app draws them (App/Sources/Engine/Effects/GamingEffectRenderer.swift). Every setting can be keyframed like
// any other effect's. Whatever changes over time without keyframes (a shake, a glitch, a pulse at a rate) is worked
// out from the media's own time and the effect's seed only, so preview and export draw the same frame.
extension EffectKind {
    /// The kinds added for gaming and short-form edits, in the order to offer them.
    public static let gaming: [EffectKind] = [
        .cameraShake, .rgbSplit, .glitch, .zoomPunch, .flash, .vhs, .radialBlur, .mirror, .kaleidoscope,
        .outlineGlow, .lensDistortion, .posterize, .invert, .letterbox, .crop, .removeBackground,
    ]

    var gamingTitle: String? {
        switch self {
        case .cameraShake: return "Camera shake"
        case .rgbSplit: return "RGB split"
        case .glitch: return "Glitch"
        case .zoomPunch: return "Zoom punch"
        case .flash: return "Flash"
        case .vhs: return "VHS"
        case .radialBlur: return "Radial blur"
        case .mirror: return "Mirror"
        case .kaleidoscope: return "Kaleidoscope"
        case .outlineGlow: return "Outline glow"
        case .lensDistortion: return "Lens distortion"
        case .posterize: return "Posterize"
        case .invert: return "Invert"
        case .letterbox: return "Letterbox"
        case .crop: return "Crop"
        case .removeBackground: return "Remove background"
        default: return nil
        }
    }

    var gamingParameters: [EffectParameter]? {
        typealias P = EffectParameter
        switch self {
        case .cameraShake:
            // Smooth random movement (not jitter) `frequency` times a second; the picture is zoomed just enough
            // that its edges never show.
            return [P(key: "amount", title: "Amount", range: 0...200, defaultValue: 24, unit: "px"),
                    P(key: "frequency", title: "Speed", range: 0.5...30, defaultValue: 12),
                    P(key: "rotation", title: "Rotation", range: 0...15, defaultValue: 1.5, unit: "°"),
                    P(key: "seed", title: "Seed", range: 0...999, defaultValue: 1)]
        case .rgbSplit:
            // Red one way, blue the other, along the angle (0 = sideways).
            return [P(key: "amount", title: "Amount", range: 0...100, defaultValue: 8, unit: "px"),
                    P(key: "angle", title: "Angle", range: 0...360, defaultValue: 0, unit: "°")]
        case .glitch:
            // `rate`: how many times a second the pattern changes.
            return [P(key: "intensity", title: "Intensity", range: 0...1, defaultValue: 0.5),
                    P(key: "blockSize", title: "Block size", range: 4...200, defaultValue: 48, unit: "px"),
                    P(key: "blockShift", title: "Block displacement", range: 0...200, defaultValue: 40, unit: "px"),
                    P(key: "sliceShift", title: "Slice offset", range: 0...400, defaultValue: 60, unit: "px"),
                    P(key: "colorJitter", title: "Colour jitter", range: 0...60, defaultValue: 10, unit: "px"),
                    P(key: "rate", title: "Speed", range: 1...30, defaultValue: 12),
                    P(key: "seed", title: "Seed", range: 0...999, defaultValue: 1)]
        case .zoomPunch:
            // `rate` 0: no pulse of its own, the picture is zoomed by `amount` (keyframe it to punch on a hit);
            // above 0: a punch that many times a second, dying away by `decay`. `blur` smears the zoom while it moves.
            return [P(key: "amount", title: "Amount", range: 0...1, defaultValue: 0.2),
                    P(key: "rate", title: "Pulses per second", range: 0...8, defaultValue: 2),
                    P(key: "decay", title: "Decay", range: 1...30, defaultValue: 8),
                    P(key: "blur", title: "Speed blur", range: 0...1, defaultValue: 0.5)]
        case .flash:
            // As for the zoom punch: `rate` 0 is a steady brightening by `amount`, for keyframing.
            return [P(key: "amount", title: "Amount", range: 0...2, defaultValue: 1),
                    P(key: "rate", title: "Flashes per second", range: 0...8, defaultValue: 1),
                    P(key: "decay", title: "Decay", range: 1...40, defaultValue: 12),
                    P(key: "bloom", title: "Bloom", range: 0...1, defaultValue: 0.5)]
        case .vhs:
            return [P(key: "amount", title: "Amount", range: 0...1, defaultValue: 0.6),
                    P(key: "scanlines", title: "Scanlines", range: 0...1, defaultValue: 0.5),
                    P(key: "lines", title: "Lines", range: 60...1080, defaultValue: 270),
                    P(key: "bleed", title: "Colour bleed", range: 0...20, defaultValue: 4, unit: "px"),
                    P(key: "noise", title: "Noise", range: 0...1, defaultValue: 0.3)]
        case .radialBlur:
            // A zoom blur from a point (fractions of the picture from its centre, y down).
            return [P(key: "amount", title: "Amount", range: 0...200, defaultValue: 30, unit: "px"),
                    P(key: "centerX", title: "Centre X", range: -0.5...0.5, defaultValue: 0),
                    P(key: "centerY", title: "Centre Y", range: -0.5...0.5, defaultValue: 0)]
        case .mirror:
            // 0 left half onto the right, 1 right onto left, 2 top onto bottom, 3 bottom onto top, 4 four ways.
            return [P(key: "mode", title: "Mode", range: 0...4, defaultValue: 0)]
        case .kaleidoscope:
            return [P(key: "segments", title: "Segments", range: 2...16, defaultValue: 6),
                    P(key: "angle", title: "Angle", range: 0...360, defaultValue: 0, unit: "°")]
        case .outlineGlow:
            // Around what is left of a cut-out picture (after Remove background, Chroma key or masks). Colour as
            // hue (190 = cyan), saturation and brightness.
            return [P(key: "width", title: "Width", range: 0...40, defaultValue: 6, unit: "px"),
                    P(key: "glow", title: "Glow", range: 0...100, defaultValue: 24, unit: "px"),
                    P(key: "intensity", title: "Intensity", range: 0...2, defaultValue: 1),
                    P(key: "hue", title: "Colour", range: 0...360, defaultValue: 190, unit: "°"),
                    P(key: "saturation", title: "Saturation", range: 0...1, defaultValue: 0.9),
                    P(key: "brightness", title: "Brightness", range: 0...1, defaultValue: 1)]
        case .lensDistortion:
            // Above 0 bulges out (fisheye), below 0 pinches in; `zoom` above 1 hides the bent edges.
            return [P(key: "amount", title: "Amount", range: -1...1, defaultValue: 0.35),
                    P(key: "zoom", title: "Zoom", range: 0.5...2, defaultValue: 1.1)]
        case .posterize:
            return [P(key: "levels", title: "Levels", range: 2...32, defaultValue: 6)]
        case .invert:
            return [P(key: "amount", title: "Amount", range: 0...1, defaultValue: 1)]
        case .letterbox:
            // Black bars for a wider shape: `ratio` is width / height (2.39 the cinema's).
            return [P(key: "ratio", title: "Shape", range: 1...4, defaultValue: 2.39),
                    P(key: "opacity", title: "Opacity", range: 0...1, defaultValue: 1)]
        case .crop:
            // Each side as a fraction of the frame cut away (what is left turns see-through, so the tracks below show).
            // `feather` softens the new edges inwards, as a fraction of the frame's height. Keyframe the sides to
            // wipe or reveal.
            return [P(key: "left", title: "Left", range: 0...1, defaultValue: 0),
                    P(key: "top", title: "Top", range: 0...1, defaultValue: 0),
                    P(key: "right", title: "Right", range: 0...1, defaultValue: 0),
                    P(key: "bottom", title: "Bottom", range: 0...1, defaultValue: 0),
                    P(key: "feather", title: "Edge feather", range: 0...0.5, defaultValue: 0)]
        case .removeBackground:
            // `subject` 0: people; 1: any main subject (iPhone and iPad on iOS 17 or later, else people).
            // `background` 0: see-through (the tracks below show), 1: the picture blurred by `blur`, 2: a colour.
            return [P(key: "subject", title: "Subject", range: 0...1, defaultValue: 0),
                    P(key: "feather", title: "Edge feather", range: 0...50, defaultValue: 3, unit: "px"),
                    P(key: "background", title: "Background", range: 0...2, defaultValue: 0),
                    P(key: "blur", title: "Background blur", range: 0...100, defaultValue: 30, unit: "px"),
                    P(key: "hue", title: "Background colour", range: 0...360, defaultValue: 120, unit: "°"),
                    P(key: "saturation", title: "Background saturation", range: 0...1, defaultValue: 1),
                    P(key: "brightness", title: "Background brightness", range: 0...1, defaultValue: 0.8)]
        default:
            return nil
        }
    }

    /// Settings that pick one of a few options rather than a amount (shown as a picker, kept on whole numbers):
    /// the option names in order.
    public func options(_ key: String) -> [String]? {
        switch (self, key) {
        case (.mirror, "mode"): return ["Left to right", "Right to left", "Top to bottom", "Bottom to top", "Four ways"]
        case (.removeBackground, "subject"): return ["People", "Any subject"]
        case (.removeBackground, "background"): return ["See-through", "Blur", "Colour"]
        case (.radiantGlow, "luminanceOnly"), (.radiantGlow, "glowOnly"): return ["Off", "On"]
        case (.radiantGlow, "blend"): return ["Add", "Screen"]
        default: return nil
        }
    }
}

/// Numbers the renderer needs for effects that move by themselves; here so they are worked out the same way on
/// every device (and tested).
public enum EffectMotion {
    /// A pulse that starts at every beat (`rate` a second, from source time 0) and dies away: 1 on the beat, then
    /// e^(−decay × seconds since). With `rate` 0 it is 1 all the time (the amount is keyframed instead).
    public static func pulse(at sourceTime: Time, rate: Double, decay: Double) -> Double {
        guard rate > 0.0001 else { return 1 }
        let seconds = sourceTime.seconds
        let period = 1 / rate
        var since = seconds.truncatingRemainder(dividingBy: period)
        if since < 0 { since += period }
        return exp(-max(decay, 0) * since)
    }

    /// Camera shake at a source time: an offset in pixels (x right, y down) and a turn in degrees. Smooth noise,
    /// the same for the same time and seed.
    public static func shake(at sourceTime: Time, amount: Double, frequency: Double, rotation: Double,
                             seed: Double) -> (x: Double, y: Double, degrees: Double) {
        let t = sourceTime.seconds * max(frequency, 0)
        let s = Int64(seed.rounded())
        return (amount * noise(t, s &* 3 &+ 1), amount * noise(t, s &* 3 &+ 2), rotation * noise(t, s &* 3 &+ 3))
    }

    /// Smooth noise in −1…1 along a line (gradient noise with random slopes at whole numbers).
    public static func noise(_ x: Double, _ seed: Int64) -> Double {
        guard x.isFinite else { return 0 }
        let i = floor(x), f = x - i
        let a = slope(Int64(i), seed), b = slope(Int64(i) + 1, seed)
        let u = f * f * f * (f * (f * 6 - 15) + 10)
        // Values at f along each slope, mixed; the largest a gradient noise reaches is 0.5, so doubled.
        return min(max(2 * (a * f + u * (b * (f - 1) - a * f)), -1), 1)
    }

    /// A number in −1…1 for a whole number and a seed.
    public static func slope(_ i: Int64, _ seed: Int64) -> Double {
        Double(hash(UInt64(bitPattern: i) &* 0x9E37_79B9_7F4A_7C15 ^ UInt64(bitPattern: seed) &* 0xC2B2_AE3D_27D4_EB4F) % 20001) / 10000 - 1
    }

    /// The step a glitch is at (it changes `rate` times a second), mixed with its seed: the same for the same time.
    public static func glitchStep(at sourceTime: Time, rate: Double, seed: Double) -> UInt64 {
        let step = Int64(floor(sourceTime.seconds * max(rate, 0.0001)))
        return hash(UInt64(bitPattern: step) &+ UInt64(bitPattern: Int64(seed.rounded())) &* 0x1000_0001_B3)
    }

    static func hash(_ v: UInt64) -> UInt64 {
        var x = v
        x ^= x >> 33; x = x &* 0xFF51_AFD7_ED55_8CCD
        x ^= x >> 33; x = x &* 0xC4CE_B9FE_1A85_EC53
        x ^= x >> 33
        return x
    }
}
