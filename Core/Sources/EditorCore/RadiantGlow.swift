import Foundation

// Radiant glow: a very wide glow from the picture's bright parts, as a camera lens and the eye see a bright light.
// The bright parts (above a threshold with a soft knee) are blurred at many sizes, each twice the last, and the sizes
// are added with weights that fade by `falloff`, so the glow reaches far yet stays strong near the light; the glow is
// added in linear light. The full drawing rule, step by step, is in docs/effects-and-keyframes.md ("Radiant glow"),
// so every renderer draws it alike. Every setting can be keyframed.
extension EffectKind {
    var radiantGlowParameters: [EffectParameter] {
        typealias P = EffectParameter
        // `radius`: the widest blur, in pixels of a 1080-high frame (up to most of the frame). `exposure`: stops
        // (×2^exposure). `threshold` and `smoothness`: where brightness starts to glow, and how softly (a knee of
        // smoothness × threshold either side). `falloff`: how fast the wider sizes fade (0 all equal, 1 fast).
        // `tintHue`/`tintAmount`: the glow's colour. `saturation` of the glow. `chromatic`: red and blue scaled
        // slightly apart from the centre. `luminanceOnly`: the glow from brightness alone (white before the tint).
        // `glowOnly`: shows the glow without the picture. `blend`: 0 add, 1 screen. `quality`: how many sizes.
        return [P(key: "radius", title: "Radius", range: 1...1000, defaultValue: 150, unit: "px"),
                P(key: "exposure", title: "Exposure", range: -4...4, defaultValue: 0),
                P(key: "threshold", title: "Threshold", range: 0...1, defaultValue: 0.6),
                P(key: "smoothness", title: "Threshold smoothness", range: 0...1, defaultValue: 0.25),
                P(key: "falloff", title: "Falloff", range: 0...1, defaultValue: 0.5),
                P(key: "tintHue", title: "Tint colour", range: 0...360, defaultValue: 30, unit: "°"),
                P(key: "tintAmount", title: "Tint amount", range: 0...1, defaultValue: 0),
                P(key: "saturation", title: "Saturation", range: 0...2, defaultValue: 1),
                P(key: "chromatic", title: "Chromatic aberration", range: 0...1, defaultValue: 0),
                P(key: "luminanceOnly", title: "Luminance only", range: 0...1, defaultValue: 0),
                P(key: "glowOnly", title: "Glow only", range: 0...1, defaultValue: 0),
                P(key: "blend", title: "Blend", range: 0...1, defaultValue: 0),
                P(key: "quality", title: "Quality", range: 4...12, defaultValue: 9)]
    }
}
