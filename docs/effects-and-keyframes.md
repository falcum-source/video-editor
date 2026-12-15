# Effects and keyframes: the shared names (Core = EditorCore, Foundation only)

Keyframe times are the clip's SOURCE time (the media's own time, `clip.sourceTime(at:)`; for pictures and
titles, which have sourceStart 0 and speed 1, that is time since the clip's start). So splits, trims and speed
changes never move keyframes relative to the picture.

```swift
public enum Easing: String, Codable, CaseIterable, Sendable { case linear, hold, easeInOut }
public struct Keyframe: Hashable, Codable, Sendable { public var time: Time; public var value: Double; public var easing: Easing }
/// A number that may change over a clip. With no keyframes it is `value`.
public struct Animatable: Hashable, Codable, Sendable {
    public var value: Double
    public var keyframes: [Keyframe]          // sorted by time, unique times
    public func value(at sourceTime: Time) -> Double   // before first: first's value; after last: last's; between: by the earlier one's easing
}

public enum EffectKind: String, Codable, CaseIterable, Sendable {
    case motionBlur, gaussianBlur, directionalBlur, sharpen, vignette, glow, chromaKey, filmGrain, pixelate
    public var title: String
    public var parameters: [EffectParameter]
}
public struct EffectParameter: Hashable, Sendable { public let key: String; public let title: String; public let range: ClosedRange<Double>; public let defaultValue: Double; public let unit: String }
public struct Effect: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var kind: EffectKind
    public var enabled: Bool
    public var parameters: [String: Animatable]   // every key of kind.parameters, nothing else
    public init(kind: EffectKind)                 // all defaults
    public func value(_ key: String, at sourceTime: Time) -> Double   // clamped to the parameter's range; default if missing
}
```
Parameters (key: range, default, unit):
- motionBlur: shutterAngle 0...720, 180, "°"; quality 1...3, 2, "" (1 = transform only, 2 = + optical flow at 1/4 size, 3 = flow at 1/2 size)
- gaussianBlur: radius 0...100, 10, "px" (px at 1080 frame height; renderer scales with frame height)
- directionalBlur: radius 0...200, 20, "px"; angle 0...360, 0, "°"
- sharpen: amount 0...2, 0.4, ""
- vignette: intensity 0...2, 0.8, ""; radius 0...2, 1, ""
- glow: intensity 0...2, 0.6, ""; radius 0...100, 20, "px"
- chromaKey: hue 0...360, 120, "°" (120 green, 240 blue); tolerance 0...1, 0.25, ""; softness 0...1, 0.1, ""; spill 0...1, 0.5, ""
- filmGrain: amount 0...1, 0.3, ""; size 0.5...4, 1, ""
- pixelate: size 1...200, 20, "px"

Clip gains (Codable with decodeIfPresent, default empty):
```swift
public var effects: [Effect]                  // applied in order, before the clip's transform
public var keyframes: ClipKeyframes            // animation of the clip's own settings
public struct ClipKeyframes: Hashable, Codable, Sendable {
    public var opacity, volume, scale, x, y, rotation: [Keyframe]   // empty = not animated
    public var isEmpty: Bool
}
extension Clip {
    /// At a TIMELINE time: the clip's settings with animation applied.
    public func opacity(at time: Time) -> Double
    public func volume(at time: Time) -> Double
    public func transform(at time: Time) -> ClipTransform
}
```
Project edits (throw EditError like the others; refuse on locked track):
```swift
@discardableResult public mutating func addEffect(_ kind: EffectKind, to clipID: UUID) throws -> Effect
public mutating func removeEffect(_ effectID: UUID, from clipID: UUID) throws
public mutating func moveEffect(_ effectID: UUID, in clipID: UUID, to index: Int) throws
public mutating func setEffectEnabled(_ effectID: UUID, in clipID: UUID, _ enabled: Bool) throws
/// Without keyframes: sets the value. With keyframes: sets (adds or replaces) the keyframe at `time` (timeline time).
public mutating func setEffectParameter(_ key: String, of effectID: UUID, in clipID: UUID, to value: Double, at time: Time?) throws
public mutating func setKeyframing(_ on: Bool, parameter key: String, of effectID: UUID, in clipID: UUID, at time: Time) throws
public enum ClipProperty: String, CaseIterable, Sendable { case opacity, volume, scale, x, y, rotation }
public mutating func setKeyframe(_ property: ClipProperty, of clipID: UUID, at time: Time, value: Double, easing: Easing = .linear) throws
public mutating func removeKeyframe(_ property: ClipProperty, of clipID: UUID, at time: Time) throws
public mutating func clearKeyframes(_ property: ClipProperty, of clipID: UUID) throws
```
