# Effects and keyframes: the shared names (Core = EditorCore, Foundation only)

Keyframe times are the clip's SOURCE time (the media's own time, `clip.sourceTime(at:)`; for pictures and
titles, which have sourceStart 0 and speed 1, that is time since the clip's start). So splits, trims and speed
changes never move keyframes relative to the picture.

```swift
/// How a value goes from a keyframe to the next one (applied from the earlier key to the next).
public enum Easing: Hashable, Codable, Sendable {
    case linear
    case hold                                   // stays at this keyframe's value until the next one
    case easeIn                                 // handles 0.42, 0, 1, 1 (CSS ease-in)
    case easeOut                                // handles 0, 0, 0.58, 1 (CSS ease-out)
    case easeInOut                              // smoothstep = handles 1/3, 0, 2/3, 1 (unchanged from before)
    case cubicBezier(x1: Double, y1: Double, x2: Double, y2: Double)   // custom, CSS cubic-bezier() style
    public static let presets: [Easing]         // [.linear, .hold, .easeIn, .easeOut, .easeInOut], in menu order
    public static var allCases: [Easing]        // = presets (kept for older screens)
    public static let handleY: ClosedRange<Double>   // -1...2
    public var title: String                    // "Linear", "Hold", "Ease in", "Ease out", "Ease in and out", "Custom"
    public var isCustom: Bool                   // true for .cubicBezier
    public var controlPoints: EasingControlPoints?   // the two handles to draw; nil for .hold
    public init(controlPoints: EasingControlPoints)  // clamps; handles equal to a named one give that one
    public var normalized: Easing               // handles clamped into range
    public func progress(_ x: Double) -> Double // 0 at 0, 1 at 1; may go past 0…1 between for a custom curve
}
public struct EasingControlPoints: Hashable, Sendable {
    public var x1, y1, x2, y2: Double
    public var clamped: EasingControlPoints
}
public struct Keyframe: Hashable, Codable, Sendable { public var time: Time; public var value: Double; public var easing: Easing
                                               public var temporal: KeyframeTemporal?; public var spatial: SpatialTangents? }   // see "Keyframe graph"
/// A number that may change over a clip. With no keyframes it is `value`.
public struct Animatable: Hashable, Codable, Sendable {
    public var value: Double
    public var keyframes: [Keyframe]          // sorted by time, unique times
    public func value(at sourceTime: Time) -> Double   // before first: first's value; after last: last's; between: by the earlier one's easing
}

public enum EffectKind: String, Codable, CaseIterable, Sendable {
    case motionBlur, gaussianBlur, directionalBlur, sharpen, vignette, glow, radiantGlow, chromaKey, filmGrain, pixelate
    // + the gaming kinds and `unsupported`: see "Gaming effects, transitions and background removal"
    public static let allCases: [EffectKind]      // every kind that can be added (not `unsupported`)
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
Easing curves: every one but `hold` is a cubic Bézier from (0, 0) to (1, 1), x = share of the time between the
two keyframes, y = share of the way from the earlier value to the next, solved for y at x like WebKit (Newton steps,
bisection fallback). `x1`, `x2` are kept inside 0…1 (time never runs back); `y1`, `y2` inside −1…2, so a custom curve
can overshoot and come back (a bounce). The value it gives is then kept inside the setting's range (clip settings,
effect, audio effect and mask numbers). The edits clamp handles; so does decoding. Saved files: the named curves stay
plain strings (`"linear"`, `"hold"`, `"easeIn"`, `"easeOut"`, `"easeInOut"`), so older files open unchanged; a custom
curve is `{"cubicBezier":{"x1":…,"y1":…,"x2":…,"y2":…}}`; an unknown name opens as linear. The same curve drives the
preview and the export: the picture (clip opacity and transform, effects, masks) through the compositor, and the
volume through the audio mix, whose ramps follow a curved volume stretch with a point every 50 ms, at least 32 points
per stretch (none closer than 5 ms). Colour: the look's intensity keyframes (`LUTReference.intensityKeyframes`) use the
same curves (`Project.setLUTIntensityKeyframeEasing(_:of:at:)`). Speed ramps (`SpeedKey.easing`) use them too, with
the handles' y kept inside 0…1 so the speed never overshoots its keys; see "Speed ramps".

Parameters (key: range, default, unit):
- motionBlur: shutterAngle 0...720, 180, "°"; quality 1...3, 2, "" (1 = transform only, 2 = + optical flow at 1/4 size, 3 = flow at 1/2 size)
- gaussianBlur: radius 0...100, 10, "px" (px at 1080 frame height; renderer scales with frame height)
- directionalBlur: radius 0...200, 20, "px"; angle 0...360, 0, "°"
- sharpen: amount 0...2, 0.4, ""
- vignette: intensity 0...2, 0.8, ""; radius 0...2, 1, ""
- glow: intensity 0...2, 0.6, ""; radius 0...100, 20, "px"
- radiantGlow ("Radiant glow"): radius 1...1000, 150, "px"; exposure -4...4, 0, "" (stops); threshold 0...1, 0.6, "";
  smoothness ("Threshold smoothness") 0...1, 0.25, ""; falloff 0...1, 0.5, ""; tintHue ("Tint colour") 0...360, 30, "°";
  tintAmount 0...1, 0, ""; saturation 0...2, 1, ""; chromatic ("Chromatic aberration") 0...1, 0, "";
  luminanceOnly 0...1, 0 (options Off/On); glowOnly 0...1, 0 (Off/On); blend 0...1, 0 (Add/Screen); quality 4...12, 9, ""
  (how many sizes). How to draw it: "Radiant glow" below.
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
/// Changes a keyframe's easing at a timeline time, keeping its value; nothing when there's no keyframe there.
public mutating func setKeyframeEasing(_ easing: Easing, _ property: ClipProperty, of clipID: UUID, at time: Time) throws
public mutating func setEffectKeyframeEasing(_ easing: Easing, parameter key: String, of effectID: UUID, in clipID: UUID, at time: Time) throws
```
EditorModel (App/Sources/Engine/EditorModel+Keyframes.swift), each one undo step "Keyframe easing", false if it
can't be done: `setKeyframeEasing(_:_:of:at:)`, `setMaskKeyframeEasing(_:_:of:in:at:)`,
`setEffectKeyframeEasing(_:parameter:of:in:at:)`, `setAudioEffectKeyframeEasing(_:parameter:of:in:at:)` (same
arguments as the Project edits).

## Radiant glow (Core: RadiantGlow.swift; Windows: render/radiant_glow.rs, render/gpu/layer.rs `radiant_glow`)

A very wide, physically based glow from the bright parts of the picture, like light scattering in a lens: it reaches
far yet stays strong near the light. `EffectKind.radiantGlow`, offered after `glow` (in Stylize). Every setting is an
ordinary effect number, so it keyframes like any other; a file saved with only some of them opens with the rest at
their defaults. Pickers: `luminanceOnly` and `glowOnly` (`options`: Off, On) and `blend` (Add, Screen), read as on when
≥ 0.5.

Draw it exactly like this, so the iPad and Windows match (Windows' processor and graphics card agree within a few
levels of 255). Everything is in **linear light, premultiplied alpha**, on the clip's picture before its transform,
in effect order. Positions are pixel middles at whole numbers; a read outside the picture takes the nearest edge
pixel; "bilinear" is the usual 4-pixel mix. `s` is the picture's pixels per pixel of a 1080-high frame.

1. **Settings at the source time.** `R = max(1, radius × s)` (pixels); `gain = 2^exposure`; `t = threshold`;
   `k = smoothness × t`; `q = 2^(−2 × falloff)`; `N = round(quality)` (4…12); `tint` = the hue `tintHue` at full
   saturation and brightness (hue 0 red, 60 yellow, 120 green…), as linear RGB.
2. **Bright part** of a pixel (straight colour `c` = rgb ÷ a): `b = max(c.r, c.g, c.b)` (with luminance only:
   `b = 0.2126 r + 0.7152 g + 0.0722 b`). If `b ≤ 0.00001` it is 0. Else `soft = clamp(b − t + k, 0, 2k)² ÷ 4k`
   (0 when `k = 0`), `kept = max(soft, b − t) ÷ b`, and the bright part is `max(c, 0) × kept` (luminance only: grey
   `b × kept`), × `a`; its alpha is 0.
3. **Halvings.** `last` = how many times the picture halves while its shorter side is still ≥ 4 before halving (at
   least 1; 1920 × 1080 gives 9). Level `j` (1, 2, …) is `max(1, ⌊w/2⌋) × max(1, ⌊h/2⌋)` of level `j − 1` (level 0
   is the picture). Each destination pixel `(x, y)` reads around the source point
   `cx = (x + 0.5) × sw ÷ dw − 0.5` (and `cy` alike) 13 bilinear reads, offsets in source pixels and weights:
   `(0,0)` 0.125; `(±1,±1)` 0.125 each; `(±2,±2)` 0.03125 each; `(0,±2)` and `(±2,0)` 0.0625 each (they add up to 1).
   Level 1 reads the picture and takes the bright part (step 2) of each of its 13 reads; the others read the level
   before as it is.
4. **Which levels, which weights.** The widest `J = clamp(round(log2 R), 1, last)`; the narrowest
   `j0 = max(1, J − N + 1)`. Weight `w_j = q^(j − j0)` for `j0 ≤ j ≤ J`, divided by their sum (so the glow holds as
   much light as the bright part, whatever its size); levels below `j0` weigh 0. Only levels 1…J are made.
5. **Back up.** `U_J = w_J × level J`; for `j = J − 1` down to 1: `U_j(x, y) = up(U_(j+1)) + w_j × level j(x, y)`,
   where `up` reads the smaller picture around the source point of `(x, y)` (as in step 3) with a 3 × 3 tent: 9
   bilinear reads one source pixel apart, weights (¼ ½ ¼) × (¼ ½ ¼).
6. **The glow at a full-size pixel** `(x, y)`: `U_1` read bilinearly at its source point, × `gain`. With chromatic aberration
   `ca > 0`, each channel is read on its own at the point `m + (p − m) × f` (`m` the picture's middle,
   `((w − 1)/2, (h − 1)/2)`; `f` = `1 − 0.05 ca` for red, 1 for green, `1 + 0.05 ca` for blue), and that point's source
   point in `U_1` is `(p + 0.5) × U_1 size ÷ picture size − 0.5`.
7. **Its colour.** `y = luma(g)`; `g = y + (g − y) × saturation`; then, when `tintAmount > 0`,
   `g += (y × tint ÷ luma(tint) − g) × tintAmount`; finally `g = max(g, 0)`.
8. **Over the picture** `p` (premultiplied): glow only → `(g, 1)` (the glow over black). Otherwise alpha
   `max(p.a, min(1, max(g.r, g.g, g.b)))`, colour `p + g` (add) or `p + g × (1 − min(p, 1))` per channel (screen).

On Windows the halvings run on the graphics card in compute passes `rg_down`, `rg_scale`, `rg_up` and `rg_compose`
(render/gpu/shaders/passes.wgsl); the largest one is a quarter of the picture's pixels, so 1440p stays quick.

## Keyframe graph: temporal and spatial interpolation (Core: KeyframeGraph.swift, KeyframeGraphEdits.swift; engine: EditorModel+KeyframeGraph.swift)

Premiere's Effect Controls graph (with After Effects' keyframe velocity) for every keyframed number of a clip.

**Temporal interpolation.** Each keyframe can have `temporal: KeyframeTemporal?`: an incoming side (linear or
Bézier) and an outgoing side (linear, Bézier or hold), a handle per side (`TemporalHandle`: `speed` = slope of the
value graph in value units per second of SOURCE time, `influence` 0…1 = how far into the stretch on that side it
reaches) and a `HandleMode` (`broken`, `continuous`: one speed through the keyframe, `auto`: worked out from the
neighbours whenever they change: the slope between them, 0 at a peak or dip, limited so it never overshoots
(Fritsch–Carlson), the straight slope at an end). A stretch is the cubic Bézier in (time, value) through both
keyframes and the earlier one's out handle / the later one's in handle (a linear side's handle lies on the straight
line at a third); it is solved for its parameter at a time (Newton, bisection fallback) and never runs back in time.
A stretch follows the handles only when both keyframes have them, else the earlier keyframe's `easing` as before.

Backward compatibility: keyframes from older files have no `temporal` and play exactly as before; the first graph
edit of a number gives all its keyframes handles made from their easing (exactly the same curve, except a custom
curve with x1 = 0 and y1 ≠ 0, which has no speed and is flattened). `easing` is kept up to date beside the handles
(the closest 0 → 1 curve, y clamped to −1…2), so versions without handles still play something close; the old
`setKeyframeEasing` edits still work and turn into handles. Saved: `"temporal": {"incoming","outgoing","mode",
"inHandle":{"speed","influence"},"outHandle":…}` and `"spatial"` only when set; unknown kinds open as linear/broken/
auto Bézier, out-of-range numbers are clamped.

```swift
public enum KeyframedProperty: Hashable, Sendable {
    case clip(ClipProperty), effect(UUID, parameter: String), audioEffect(UUID, parameter: String)
    case mask(UUID, MaskParameter), shape(UUID, GraphicParameter), lutIntensity
}
public enum KeyframeInterpolation: String, CaseIterable { case linear, bezier, autoBezier, continuousBezier, hold, easeIn, easeOut, easyEase; var title: String }
public enum TemporalSide { case linear, bezier, hold }      public enum HandleMode { case broken, continuous, auto }
public enum KeyframeHandleSide { case incoming, outgoing }
public struct TemporalHandle { var speed: Double; var influence: Double }   // defaultInfluence 1/3
public struct KeyframeTemporal { var incoming, outgoing: TemporalSide; var mode: HandleMode; var inHandle, outHandle: TemporalHandle
                                 var interpolation: KeyframeInterpolation? }   // nil: a mix no menu item gives
// Keyframe gains: temporal: KeyframeTemporal?, spatial: SpatialTangents?

// Project (Core). Times are TIMELINE times; keyframes are found within half a frame of them (they needn't be on a frame).
func graphSamples(property: KeyframedProperty, clip: UUID, range: TimeRange, count: Int) throws -> KeyframeGraph
func keyframeTimes(_ p: KeyframedProperty, of clipID: UUID) throws -> [Time]                        // select all
mutating func setKeyframeInterpolation(_ kind: KeyframeInterpolation, _ p: KeyframedProperty, of clipID: UUID, at times: [Time]) throws
@discardableResult mutating func moveKeyframes(_ p: KeyframedProperty, of clipID: UUID, at times: [Time], by: Time, valueBy: Double = 0) throws -> [Time]
mutating func setKeyframeHandle(_ p:, of:, at time: Time, side: KeyframeHandleSide, toTime: Time, value: Double, breakHandles: Bool = false) throws   // drag in graph space
mutating func setKeyframeHandle(_ p:, of:, at time: Time, side:, speed: Double /* per timeline second */, influence: Double, breakHandles: Bool = false) throws
func copyKeyframes(_ p: KeyframedProperty, of clipID: UUID, at times: [Time]) throws -> KeyframeClipboard   // times from the first, timeline time
@discardableResult mutating func pasteKeyframes(_ board: KeyframeClipboard, into p: KeyframedProperty, of clipID: UUID, at time: Time) throws -> [Time]

public struct KeyframeGraph {
    var samples: [KeyframeGraphSample]    // time (timeline), value (as it plays, in range), speed (per TIMELINE second)
    var keyframes: [KeyframeGraphKey]     // time, sourceTime, value, interpolation, mode, inHandle/outHandle: KeyframeGraphHandle?, roving
    var valueBounds, speedBounds: ClosedRange<Double>   // for fitting the view (handles included in valueBounds)
    var showsPathDistance: Bool           // Position X on a motion path: the distance along it (see below)
}
public struct KeyframeGraphHandle { var time: Time; var value: Double; var speed: Double; var influence: Double }   // its end in graph space
```
- Samples: `count` even ones over the range plus every keyframe in it and the moment just before a hold's jump, so
  joining them with lines draws holds upright. Handles only for Bézier sides with a keyframe on that side (also for
  old keyframes, from their easing: dragging one gives the list handles).
- Moves put the offset on the frame grid; they must stay inside the clip and can't pass or land on a keyframe that
  isn't moving (`outOfRange`; a drag just keeps its last good position). Values are clamped to the range.
- A handle drag: influence = how far the point is into the stretch (0.001…1), speed = the slope to it; a point on the
  wrong side counts as at the keyframe. Continuous/auto keyframes turn the other handle (auto becomes continuous)
  unless `breakHandles`. Interpolations: Linear; Bezier (both sides Bézier, handles broken; a linear side starts on
  the straight line); Continuous (one speed: the mean, or the auto one); Auto; Hold (outgoing); Ease In / Ease Out
  (that side Bézier, speed 0, influence 1/3); Easy Ease (both, continuous).
- Paste: keyframes landing outside the clip are left out, one at a keyframe's time replaces it; pasting into a
  picture setting of a sound clip is `wrongTrackKind`; an empty board `nothingToPaste`. Speeds are kept as they are
  (per source second), so a paste onto a clip at another speed keeps the handles' slope in the media's time.
- Errors as elsewhere: `trackLocked`, `noSuchClip`, `noSuchEffect`, `noSuchMask`, `GraphicError`, `outOfRange`.

**Spatial interpolation (motion path).** `ClipKeyframes.motionPath: MotionPathSettings?` (nil: Position X and Y
animate on their own, as before). When set, Position X and Y keep keyframes at the same times (an edit of one adds
or removes the other's; `syncMotionPath`) and the position follows a cubic Bézier through the points, curved by the
tangents kept on the Position X keyframes (`SpatialTangents`: `interpolation` linear (corner) / bezier / continuous
/ auto (along the line from the point before to the one after, scaled by the two stretches' lengths; none at the
ends), `inX, inY, outX, outY` in position units from the point, `roving`). Lengths are measured as seen (x in frame
widths × `aspect`, so in frame heights). Within a stretch the clip moves along the curve by distance, timed by
Position X's keyframes: their handles' speeds are then frame heights per second along the path (After Effects'
speed graph), so `graphSamples(.clip(.x))` shows the distance travelled (`showsPathDistance`) and timing edits on
Position X or Y act on it; Position Y's graph shows the y values without handles. A clip never overshoots past a
point along the path. Roving points (never the first or last) get their times from the distance, and the timing
through a run of them is linear: all middle points roving = one even speed from the first keyframe to the last.
Older versions see ordinary X and Y keyframes (they play straight lines with the path's easing). Attaching a clip
to a tracked path (`attach(_:to:of:anchor:)`) and auto reframe turn the motion path off.

```swift
public struct PathPoint { var x, y: Double }
public enum SpatialInterpolation: String, CaseIterable { case linear, bezier, continuousBezier, autoBezier; var title: String }
public var followsMotionPath: Bool                 // on ClipKeyframes: on, with ≥ 2 points
mutating func setMotionPath(_ on: Bool, of clipID: UUID) throws            // on: smooth through the points; off: X and Y take the path's easing
mutating func setSpatialInterpolation(_ kind: SpatialInterpolation, of clipID: UUID, at times: [Time]) throws
mutating func setMotionPathTangent(of clipID: UUID, at time: Time, side: KeyframeHandleSide, to handleEnd: PathPoint, breakTangents: Bool = false) throws
mutating func moveMotionPathPoint(of clipID: UUID, at time: Time, to point: PathPoint) throws
mutating func setMotionPathRoving(_ on: Bool, of clipID: UUID, at times: [Time]? = nil) throws   // nil: every middle point (constant speed)
func motionPath(of clipID: UUID, count: Int = 200) -> MotionPathGraph?
public struct MotionPathGraph { var points: [Point] /* time, position, inHandle, outHandle (ends), interpolation, roving */
                                var curve: [PathPoint]; var frameDots: [PathPoint] /* one per frame */; var length: Double; var constantSpeed: Bool }
```
The path refuses clips on sound tracks (`wrongTrackKind`) and, but for `setMotionPath`, needs it on (`outOfRange`).

EditorModel (each one undo step, false/nil when refused; wrap drags in `beginDrag()`/`endDrag(name)`):
`keyframeGraph(_:of:range:count:)`, `allKeyframeTimes(_:of:)`, `setKeyframeInterpolation(_:_:of:at:)` ("Keyframe
interpolation"), `moveKeyframes(_:of:at:by:valueBy:) -> [Time]?` ("Move keyframes"), both `setKeyframeHandle`
("Keyframe handle"), `copyKeyframes(_:of:at:)` (kept in memory, `canPasteKeyframes`), `pasteKeyframes(into:of:at:)
-> [Time]?` ("Paste keyframes"), `motionPath(of:)`, `setMotionPath`, `setSpatialInterpolation`,
`setMotionPathTangent`, `moveMotionPathPoint`, `setMotionPathRoving` ("Motion path").

Suggested UI (Premiere-like):
- A graph panel under each keyframed row in the inspector (or a sheet on iPhone): value graph on top, speed graph
  below, toggled like Premiere's twirl-down. Draw `samples` as a polyline; keyframes as diamonds (hold: a square
  half, Bézier: an hourglass, auto: a circle, as Premiere); handles as lines from the keyframe to a dot. Fit the
  view to `valueBounds`/`speedBounds` with a little margin; pinch to zoom time, two-finger drag to scroll.
- Tap selects, Shift/second-finger tap adds, a marquee drag selects several, "Select All" = `allKeyframeTimes`.
  Drag selected keyframes inside `beginDrag`/`endDrag("Move keyframes")` calling `moveKeyframes` with the offset
  from the drag's start against the times at the start (keep the returned times as the new selection). Dragging
  only up/down after a short hold changes values only (as Premiere's Shift).
- Drag a handle dot: `setKeyframeHandle(..., toTime:value:)` with the finger's graph point; with the
  Option/second-finger modifier pass `breakHandles: true`. A long press on a keyframe opens the interpolation menu
  (`KeyframeInterpolation.allCases`, `title`, ticked by `interpolation`) for the whole selection, plus Copy / Paste
  (paste at the playhead) and a "Keyframe Velocity…" sheet with speed and influence fields per side.
- Motion path: while Position is selected, draw `motionPath(of:)` over the preview: the `curve`, `frameDots` (closer
  dots = slower), points as squares with tangent handles. Drag a point = `moveMotionPathPoint`, a handle =
  `setMotionPathTangent`; the point's menu: Spatial Interpolation (Linear / Bezier / Continuous / Auto) and "Rove
  Across Time"; Position's menu: "Motion Path" on/off and "Constant Speed" (`setMotionPathRoving(true, at: nil)`).
  When `showsPathDistance`, label the X graph "Position (speed along path)".

## Blend modes and masks (Core: Masks.swift)

```swift
public enum BlendMode: String, Codable, CaseIterable, Sendable {
    case normal, multiply, screen, overlay, softLight, hardLight, darken, lighten, colorDodge, colorBurn
    case difference, exclusion, add, hue, saturation, color, luminosity
    public var title: String
}
public enum MaskShape: String, Codable, CaseIterable, Sendable { case rectangle, ellipse; public var title: String }
public enum MaskParameter: String, CaseIterable, Sendable {
    case centerX, centerY, width, height, rotation, feather, roundness, opacity
    public var title: String; public var range: ClosedRange<Double>; public var defaultValue: Double; public var unit: String
}
public struct Mask: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var shape: MaskShape
    public var inverted: Bool
    public var centerX, centerY, width, height, rotation, feather, roundness, opacity: Animatable
    public init(shape: MaskShape, inverted: Bool = false)       // all defaults
    public subscript(_ parameter: MaskParameter) -> Animatable
    public func value(_ parameter: MaskParameter, at sourceTime: Time) -> Double   // clamped to the range
}
// Clip gains (decodeIfPresent): blendMode: BlendMode (.normal), masks: [Mask] ([])
```
Mask numbers (range, default, unit), in the clip's OWN picture (they move, scale and turn with the clip):
- centerX, centerY: −2…2, 0: from the picture's centre in picture widths/heights, y down (like ClipTransform)
- width, height: 0…4, 0.5: share of the picture's width/height
- rotation: −36000…36000, 0, "°" clockwise · feather: 0…500, 20, "px" (at a 1080-high frame, centred on the edge)
- roundness: 0…1, 0 (rectangle corners) · opacity: 0…1, 1

Combining: what any non-inverted mask covers shows (the strongest wins); each inverted mask then cuts a hole. Only
inverted masks: everything shows but their holes. Keyframes are in source time, as for effects.

Project edits (EditError; locked track refused; masks and blend modes only on video-track clips):
```swift
public mutating func setBlendMode(_ mode: BlendMode, of clipID: UUID) throws
@discardableResult public mutating func addMask(_ shape: MaskShape, to clipID: UUID) throws -> Mask
public mutating func removeMask(_ maskID: UUID, from clipID: UUID) throws                       // .noSuchMask
/// Shape, inverted and plain values (clamped); id and keyframes are kept.
public mutating func updateMask(_ maskID: UUID, in clipID: UUID, _ change: (inout Mask) -> Void) throws
/// Like setEffectParameter: no keyframes → the value; with keyframes → the keyframe at `time`.
public mutating func setMaskParameter(_ p: MaskParameter, of maskID: UUID, in clipID: UUID, to value: Double, at time: Time?) throws
public mutating func setMaskKeyframe(_ p: MaskParameter, of maskID: UUID, in clipID: UUID, at time: Time, value: Double, easing: Easing = .linear) throws
public mutating func removeMaskKeyframe(_ p: MaskParameter, of maskID: UUID, in clipID: UUID, at time: Time) throws
public mutating func clearMaskKeyframes(_ p: MaskParameter, of maskID: UUID, in clipID: UUID) throws
public mutating func setMaskKeyframeEasing(_ easing: Easing, _ p: MaskParameter, of maskID: UUID, in clipID: UUID, at time: Time) throws   // keeps the value
```
`adjust` doesn't change blend modes or masks; use these. `hasKeyframe(mask[p].keyframes, of: clip, at:)` for a
filled keyframe button.

## Audio effects (on the sound of any clip with sound)
`Project.hasSound(clip)`: a sound file, or a video file with sound (on either kind of track). Pictures, titles
and silent videos are refused with `EditError.noSound`. Keyframe times are source times, as above.
```swift
public enum AudioEffectKind: String, Codable, CaseIterable, Sendable {
    case equalizer, highPass, lowPass, compressor, noiseGate, reverb, delay, pitch, voiceEnhance
    case denoise, deEss, deHum                       // see "Loudness, noise reduction and mixer"
    case limiter                                     // see "Track effects, submixes and sends"
    case mood                                        // a sound mood, see "Sound moods" below
    public var title: String
    public var parameters: [EffectParameter]       // units "dB", "Hz", "ms", "st" (semitones) or ""
}
public struct AudioEffect: Identifiable, Hashable, Codable, Sendable {   // like Effect
    public var id: UUID; public var kind: AudioEffectKind; public var enabled: Bool
    public var parameters: [String: Animatable]
    public var mood: SoundMood?                     // .mood only (always set there), nil for the others
    public init(kind: AudioEffectKind)              // a .mood starts as .behindWall
    public init(mood: SoundMood)
    public var title: String                        // the mood's title for .mood, else kind.title (use it for names)
    public func value(_ key: String, at sourceTime: Time) -> Double
}
public var audioEffects: [AudioEffect]              // on Clip, run in order, after the clip's volume and fades
@discardableResult public mutating func addAudioEffect(_ kind: AudioEffectKind, to clipID: UUID) throws -> AudioEffect
public mutating func removeAudioEffect(_ effectID: UUID, from clipID: UUID) throws
public mutating func moveAudioEffect(_ effectID: UUID, in clipID: UUID, to index: Int) throws
public mutating func setAudioEffectEnabled(_ effectID: UUID, in clipID: UUID, _ enabled: Bool) throws
public mutating func setAudioEffectParameter(_ key: String, of effectID: UUID, in clipID: UUID, to value: Double, at time: Time?) throws
public mutating func setAudioEffectKeyframing(_ on: Bool, parameter key: String, of effectID: UUID, in clipID: UUID, at time: Time) throws
public mutating func setAudioEffectKeyframeEasing(_ easing: Easing, parameter key: String, of effectID: UUID, in clipID: UUID, at time: Time) throws
public mutating func removeAudioEffectKeyframe(parameter key: String, of effectID: UUID, in clipID: UUID, at time: Time) throws
```
Parameters (key: range, default, unit):
- equalizer: low −24...24, 0, "dB" (shelf at 120 Hz); mid −24...24, 0, "dB"; midFrequency 200...5000, 1000, "Hz"; high −24...24, 0, "dB" (shelf at 8 kHz)
- highPass: frequency 20...2000, 80, "Hz"; resonance 0.5...10, 0.7071, "" (the Q: 0.7071 flat, higher rings at the cutoff)
- lowPass: frequency (title "Cutoff") 50...20000, 8000, "Hz"; resonance 0.5...10, 0.7071, "" (as high pass). Older
  files open with a flat resonance; the range used to start at 500 Hz
- compressor: threshold −60...0, −18, "dB"; ratio 1...20, 4, ""; attack 0.1...200, 10, "ms"; release 10...2000, 150, "ms"; makeup 0...24, 0, "dB"
- noiseGate: threshold −90...0, −50, "dB"
- reverb: mix 0...1, 0.3, ""; size 0...1, 0.5, ""
- delay (title "Echo"): time 1...2000, 250, "ms"; feedback 0...0.95, 0.35, ""; mix 0...1, 0.3, ""
- pitch: semitones −12...12, 0, "st" (keeps the speed)
- voiceEnhance: amount 0...1, 0.5, "" (high pass, less mud, more presence, gentle compression)
- denoise (title "Noise reduction"): amount 0...1, 0.6, "" (0 nothing, 1 up to 30 dB less noise)
- deEss (title "De-esser"): frequency 2000...12000, 6000, "Hz"; threshold −60...0, −30, "dB"; range 0...24, 8, "dB"
- deHum (title "Hum removal"): frequency 45...65, 50, "Hz"; harmonics 1...8, 4, ""; amount 0...1, 1, ""
- limiter (title "Limiter"): gain 0...24, 0, "dB" (input gain); ceiling −24...0, −1, "dB"; release 10...1000, 100, "ms".
  No look-ahead, so no delay (sample peaks, not true peaks); mostly for submixes and the master (next sections)
- mood (title "Sound mood"; show `effect.title`): amount 0...1, 1, ""; tone −1...1, 0, ""; space 0...2, 1, "";
  character 0...2, 1, "" (see "Sound moods")

Splitting and duplicating give the copies new audio effect ids; `detachAudio` moves the video clip's audio effects
to the new sound clip (same ids) and leaves the video clip with none.

### Enhance voice

Use `model.enhanceVoice(clipID:strength:)` on a picture with linked audio or a sound clip. The default strength
is 0.7. Reapplying enables the existing effect and replaces its strength automation with the requested value.
`model.setVoiceMic(_:of:in:)` changes the microphone without touching automation. The effect uses
`AudioEffectKind.enhanceVoice`, separate from the older `.voiceEnhance` preset. It stores a `voiceMic` of
`general`, `headset`, `deskMic`, `laptop` or `phone`. Bypass and a strength that stays at zero both pass
the original audio without delay. Active cleanup adds one analysis frame (1024 samples at 48 kHz). When strength
changes through zero, the delay stays constant so the sound keeps its place. A seek starts at the destination’s
strength. A strength-only cut through the same recording and microphone keeps the leading cleanup stages running
across the cut. Switching streams, changing profiles, adding fades or censoring speech starts a separate pass.

Learning noise uses the selected sound stream and keeps strength keyframes, microphone choice and bypass.
Choose one stream before learning a profile from a recording with merged audio.

Actions `audio.enhanceVoice` (strength 0–1) and `audio.makeVoiceLevel` (−30 to −10 LUFS, default −16) work on
the selected clip and selected sound clips respectively. Levelling measures each clip with its effects up to
three times, compensating for compression. It uses clip gain, so the existing +12 dB limit still applies.
Cancelling or changing the project while measuring discards all pending gain changes.

### Sound moods (Core: SoundMoods.swift, MoodDSP.swift; engine: Audio/AudioMoods.swift)
One-tap effects that make a sound seem to come from somewhere or someone else. Each is a designed chain of DSP, not
one filter, turned by ONE `amount` (0 untouched, 1 the full mood). Keyframe `amount` to fade a mood in and out (muffled
hearing after an explosion coming back): inside, it is glided over ~15 ms and every block follows it (filters glide
from wide open to their place on a log scale, bells, gain, pitch, drive, modulation, noise and room grow with it, the
ringing tone with its square so it dies sooner than the muffle); below 0.25 the result also crossfades to the sound
itself, and at exactly 0 the sound passes untouched, bit for bit (tested). Advanced: `tone` (−1 darker … +1 brighter:
moves the filters an octave), `space` (0 dry … 2 twice the room: reverb, echo), `character` (0 … 2: what makes the
mood: wobble, bubbles, ringing, hiss and squelch, distortion, ring modulation, pitch).
```swift
public enum SoundMood: String, Codable, CaseIterable, Sendable {   // menu order; `group`: muffled, devices, places, voices
    case behindWall, nextRoom, underwater, muffled, earRinging
    case phoneCall, walkieTalkie, megaphone, carRadio, smallSpeaker
    case farAway, helmet, smallRoom, bigHall, cave, stadium
    case slowed, chipmunk, deepVoice, robot, alien, monster
    var title: String; var summary: String; var symbol: String; var group: Group   // Group.title for headers
    var fade: [EffectPreset.Key]                    // earRinging: holds 0.5 s, wears off by 4.5 s; others none
    var recipe: SoundMoodRecipe                     // what the chain is made of
}
@discardableResult mutating func addSoundMood(_ mood: SoundMood, to clipID: UUID, at time: Time? = nil) throws -> AudioEffect
    // after the clip's audio effects; a mood with a `fade` gets amount keyframes from `time` (none without a time)
mutating func setSoundMood(_ mood: SoundMood, of effectID: UUID, in clipID: UUID) throws   // .mood only; keeps settings
final class SoundMoodProcessor { init(mood:sampleRate:channels:); set(amount:tone:space:character:); process(_:count:frames:); reset() }
```
Engine: `EditorModel.addSoundMood(_:to:)` (the selected clip's sound, undo step named after the mood; earRinging
fades from the playhead), `setSoundMood(_:of:in:)`. Actions: `audio.mood.<rawValue>` ("Sound Mood: Underwater"…),
optional clip argument. Also works as a track/submix/master effect (`addMixEffect(.mood, …)` starts as Behind a wall).

How each is built (values at amount 1; LP/HP = 12 dB/octave low/high pass, cascaded when two are listed):
- Behind a wall: LP 650 Hz (Q 0.55) + LP 1.8 kHz, +4 dB at 180 Hz, small dark room (12 %), −6 dB
- Next room: LP 1.1 kHz + 3 kHz, +2 dB at 250 Hz, room 25 % with 12 ms pre-delay, dry 0.8, −4 dB
- Underwater: resonant LP 420 Hz (Q 1.4) + 1 kHz, +4 dB at 250 Hz, 0.7 Hz pitch wobble (3 ms), 2.5 Hz tremolo,
  bubbles (rising blips, ~3 a second, only while there is sound), dark reverb, −3 dB
- Muffled: LP 450 + 900 Hz, low shelf +3 dB, −6 dB
- Ears ringing: LP 350 + 800 Hz, −9 dB, a 3.6 kHz tone at −16 dBFS (× amount²); added with keyframes from the playhead
- Phone call: HP 320 Hz ×2, LP 3.4 kHz ×2, +4 dB at 1.5 kHz, soft-clip drive 1.8
- Walkie-talkie: HP 500 ×2, LP 2.7 kHz ×2, +6 dB at 1.8 kHz, drive 5, hiss −34 dB while the carrier is open (held
  0.15 s through gaps), a squelch burst when it closes after ≥ 0.25 s
- Megaphone: HP 550 ×2, LP 4.2 + 6 kHz, +8 dB at 2 kHz, drive 3.5, 120 ms slap echo
- Car radio: HP 110, LP 6 + 9 kHz, +5 dB boom at 120 Hz, −3 dB at 2.5 kHz, drive 1.5, tiny cabin
- Small speaker: resonant HP 650 Hz (Q 1.3), LP 7.5 kHz, +4 dB at 2.5 kHz, drive 1.3
- Far away: HP 180, LP 2.2 kHz, reverb 50 % (size 0.7, 60 ms pre-delay), dry 0.35, −8 dB
- Inside a helmet: HP 120, LP 5 kHz, +6 dB at 500 Hz (Q 2), +3 dB at 1.2 kHz, 1.6 ms comb, tiny reflections
- Small room / Big hall: reverb 30 % size 0.35 / 40 % size 0.85 (25 ms pre-delay)
- Cave: reverb 45 % size 0.95 (40 ms) + 320 ms echoes; Stadium: reverb 30 % size 0.9 + 220 ms echoes
- Slowed and dreamy: −3 semitones, LP 7 kHz, reverb 35 % size 0.8
- Chipmunk: +7 st (character 2: +12), HP 150; Deep voice: −6 st, low shelf +3 dB
- Robot: 70 Hz ring modulation (depth 0.8), 5 ms metallic comb, drive 1.2
- Alien: +3 st, 450 Hz ring modulation (0.5), 5 Hz wobble, reverb; Monster: −8 st, low shelf +5 dB, drive 2.5, reverb
Distortion takes back half its small-signal gain (in dB), so crunchy moods aren't much louder. Pitch moods delay the
sound by ~25 ms while they shift (like Pitch) and fade in over 50–100 ms after a seek; while a pitch or echo mood is
at amount 0 it keeps listening, so turning it up doesn't start from silence.

## Title and caption styles (Core: Looks.swift, TitleAnimation.swift, Captions.swift)
`TitleContent` gains (all decode from older files; sizes are fractions of the letters' size unless said):
```swift
public var backgroundStyle: TitleBackgroundStyle   // .none, .box (one box, as before), .pill (one per line); colour is `background`
public var outline: RGBA?; public var outlineWidth: Double          // 0…0.5, default 0.08
public var shadow: RGBA?; public var shadowRadius: Double           // 0…2, default 0.15
public var shadowOffsetX, shadowOffsetY: Double                     // −1…1, right and down (default 0, 0.06)
public var uppercase: Bool                                          // shown in capitals; `displayText`
public var highlight: RGBA?                                         // colour of the word being said (crossfades)
public var highlightBackground: RGBA?                               // box behind the word being said (glides)
public var emphasisColor: RGBA?                                     // colour (and a little bigger) for emphasised words
public var animation: TitleAnimation
public var words: [TitleWord]                                       // timing per word; empty = spread over the clip
public func withLook(of look: TitleContent) -> TitleContent        // keeps text and words
TitleFont.choices: [TitleFont]                                      // name, postScriptName
public struct TitleAnimation { var inStyle: TextAnimationStyle; var outStyle: TextOutStyle; var inDuration, outDuration: Time }
public enum TextAnimationStyle { case none, fade, pop, scaleUp, slideUp, bounce, typewriter, wordPop, karaoke, punch; var title: String; var isPerWord: Bool }
public enum TextOutStyle { case none, fade, pop, slideDown; var title: String }
public struct TitleWord { var text: String; var start: Time; var duration: Time; var emphasis: Bool }   // start: since the clip's start
```
Captions: `CaptionStyle.presets: [CaptionPreset]` (`id`, `name`, `style`; ids clean, boxed, pop, karaoke, wordBox,
boldOutline, gamerPunch, bounce, typewriter, neon, pill, minimalLower), `CaptionStyle.preset(id:)`. Captions keep the
heard words' timing (`Project.timedCaptionLines`, `addCaptions(timed:style:)`); words typed with "!" or in capitals
are emphasised. `Project.restyleCaptions(trackID:style:)` changes the look of every caption on a track.
Model: `EditorModel.captionPresets`, `restyleCaptions(trackID:style:)` ("Caption style"),
`setSelectedTitleLook(_:)` ("Title style"), `generateCaptions(locale:style:listenTo:)`.

What captions listen to (Core: CaptionListening.swift, SpeechPresence.swift; engine: Captions.swift):
```swift
public enum CaptionAudioChoice { case automatic, everything, tracks([UUID]) }   // listenTo:, default .automatic
public struct CaptionAudioSource { trackID, name, kind, looksLikeVoice: Bool, streams: [String] }   // for a picker
model.captionAudioSources: [CaptionAudioSource]      // tracks with sound (video tracks for videos playing their own)
Project.captionListening(_:) -> Project              // the timeline as captions hear it (never saved)
Project.captionsPreferVoiceStreams: Bool             // .automatic differs from .everything
SpeechPresence.analyze(_ samples: [Float], sampleRate:) -> SpeechPresence   // isSilent, mayHaveSpeech
```
- `.automatic` (default): files with several sound tracks (game recordings) are heard through their voice streams
  only (`MediaItem.likelyVoiceStreams`: tracks named like a microphone or voice chat, else the mono tracks next to a
  stereo one), even where the timeline plays another stream of them; everything else as it plays. When that finds
  no words it listens again to everything as it plays. `.tracks`: only those tracks, even muted ones.
- Each piece (about a minute) is mixed down with AVAssetReader as export reads the sound, at 16 kHz mono, and
  checked first: a silent piece isn't sent to the recogniser. A piece the device's recogniser fails on is tried
  again with Apple's server. A language that isn't offered ("English (Belgium)") is heard in the same language of
  another region (British English first).
- Messages say which it was: "Couldn't hear anything" (all silent), "Something that sounds like speech was heard,
  but no … words could be made out" (speech-like sound, no words), "Speech recognition failed: <reason>",
  "… can't be recognised on this device without the internet", or "No speech was found on the timeline (<language>)".
The movement of a frame: `TitleContent.layout(at:clipDuration:wordClockOffset:) -> TitleFrameState`
(`clip.titleLayout(at:)` for a timeline time), drawn by the engine's `TitleRenderer`.
```swift
TitleWordState { opacity, scale, offsetX, offsetY, rotation, emphasis, isCurrent
                 highlight: Double                 // 0…1, the colour's blend towards `highlight` (`highlighted`: ≥ 0.5)
                 visibleCharacters: Int?; nextCharacterOpacity: Double }   // typewriter: the next letter fading in
TitleFrameState { opacity, scale, offsetX, offsetY, words, box: TitleHighlightBox? }
TitleHighlightBox { from: Int?; to: Int; progress: Double }   // eased; from nil: grows in on the first word
func forDrawing(_ content: TitleContent) -> TitleFrameState   // drops what the look doesn't draw, rounds blends
RGBA.mixed(with:amount:)
```
Everything is worked out from the time alone and moves smoothly (no value leaps from one frame to the next, tested at
60 fps and finer for every caption look, also with words of 45 ms): no linear ramps. The highlight colour crossfades
between words (sine in-out, 0.1 s, 0.06 s at least, less for quick words so a word said in 120 ms still fully lights);
the box behind the word being said glides from the word before with an ease-out (0.15 s, at most 0.8 of the word's
time, so it lands before the next), fading across a line break instead and growing in on the first word; it follows
the word's own pop. Karaoke: the word being said grows with a pop and settles back eased as the next starts; a page
comes in with a quick fade and rise (0.16 s, at most a quarter of the clip) rather than cutting. Word pop and punch:
eased fades (opacity in the first 40% / 50% of the pop), punch's shake dies away squared. Typewriter: each letter
fades in (without timing, the whole text types with a sine in-out over the in-time; with timing, at an even speed
while each word is said). Whole-title pop and bounce fade in eased.

## Linked clips: a video's picture and sound (Core: Links.swift, engine: EditorModel+Links.swift)

A video with sound placed on a video track (`model.place`, imports, the gallery) goes on two tracks: its picture on
the video track and its sound as a clip of its own on an audio track (A1, or the first free audio track, else a new
one), linked by `Clip.linkID` (nil: not linked; old projects have no links and play a video clip's own sound).

```swift
public var linkID: UUID?                                    // on Clip; same id = one link group
// Core (Project)
public mutating func insert(media:inTrack:at:mode:linkSound: Bool = true) throws -> Clip   // gives the picture
public func linkedClips(of clipID: UUID) -> [Clip]          // the clip first, then its linked clips
public func linkedSound(of clip: Clip) -> Clip?             // a picture's linked sound clip
public func playsOwnSound(_ clip: Clip) -> Bool             // false for a picture whose sound is a linked clip
public mutating func unlink(_ clipID: UUID) throws          // the whole group; the picture becomes muted
@discardableResult public mutating func link(_ clipIDs: [UUID]) throws -> UUID   // EditError.notLinkable
// Engine (EditorModel)
func linkedClips(of id: UUID) -> [Clip]
var selectionIsLinked: Bool
func soundClip(of id: UUID) -> Clip?                        // where volume, fades and audio effects belong
func unlinkSelection()
@discardableResult func linkSelection(_ ids: [UUID]) -> Bool
```
Move, trim (both edges), split, split-all, delete (and ripple delete), duplicate and speed act on the whole group,
so its clips always start and end together. A ripple also moves the tracks of linked clips along. If any clip of
the group is on a locked track the edit is refused (`trackLocked`); `EditError.linkedClipInTheWay` when a linked
clip blocks it. `detachAudio` on a linked picture only unlinks. Audio effects can't go on a linked picture
(`noSound`): put them on `soundClip(of:)`. `snapPoints(ignoring:)` ignores the linked clips too.

For the timeline: draw the sound clip on its audio track; when one clip of a group is selected, show the whole
group selected (`linkedClips(of:)`); a video clip with `playsOwnSound == false` has no waveform strip of its own;
"Unlink" / "Link" in the clip menu.

### Files with several sound tracks (Core: AudioStreams.swift; engine: EditorModel+AudioStreams.swift)
Game recordings often hold the game, the microphone and voice chat on sound tracks of their own (OBS tracks; an
iPhone or iPad screen recording with the microphone on). Import notes every one (`MediaItem.audioStreams`; files
brought in before are read when the project opens, with no undo step, and keep playing their first track).
```swift
public struct MediaAudioStream { index, trackID, channels, name: String?, language: String?, duration, enabled; label }
public var audioStreams: [MediaAudioStream]?          // on MediaItem; nil: not noted (counts as one stream)
MediaItem.audioStreamCount, likelyVoiceStreams: [Int]
public var audioStream: Int?                          // on Clip; nil: the first; Clip.allAudioStreams (-1): all mixed
Clip.audioStreams(of count:) -> [Int]; Project.audioStreams(of clip:) -> [Int]
public enum AudioStreamLayout { case separate, merged }        // ProjectSettings.audioStreamLayout (default separate)
// Core (Project)
insert(media:inTrack:at:mode:linkSound:streams: AudioStreamLayout? = nil)   // also append(…streams:), insert(item:…streams:)
setAudioStream(_ clipID:, to: Int?) throws            // outOfRange for a stream the file doesn't have; noSound
mergeAudioStreams(_ clipID:) throws -> Clip           // one clip of them all (the top sound clip stays)
separateAudioStreams(_ clipID:) throws -> [Clip]      // a linked clip per stream, on free audio tracks below
Waveform.combined(_:) -> Waveform?                    // several streams drawn as one
// Engine (EditorModel)
func audioStreams(of mediaID: UUID) -> [MediaAudioStream]
var audioStreamLayout: AudioStreamLayout; func setAudioStreamLayout(_:) -> Bool      // "Audio tracks"
func place(_ mediaID:, streams:); func placeItem(_:at:track:mode:streams:)            // a choice for one placing
func audioStream(of clipID: UUID?) -> Int?; func setAudioStream(_ stream: Int, clipID: UUID?) -> Bool   // "Audio track"
func mergeAudioStreams(clipID:) -> Bool; func separateAudioStreams(clipID:) -> Bool
waveforms.waveform(for clip: Clip, of item: MediaItem, completion:)    // the clip's stream(s); also (for:stream:completion:)
```
- Placing a video with N streams (as Premiere does): N linked sound clips on N audio tracks (the first free track
  and the ones below it, adding tracks), one per stream; with `.merged` one sound clip playing them all. On an
  audio track: its streams on that track and the ones below it. Unlinked (`linkSound: false`) the picture plays
  them all itself. Three-point edits follow the project's layout; a multicam angle plays all of its file's streams.
- The stream clips are ordinary linked clips: move, trim, split, ripple, delete, duplicate, copy and paste, nest and
  speed act on them together, each keeping its stream. Replacing the media drops the clips of streams the new file
  doesn't have.
- Every stream plays: the timeline builder puts each stream a clip plays on its own composition track with the
  clip's volume, fades, effects and track fader. Proxies take the sound from the original; an optimised
  (constant-frame-rate) copy keeps every sound track; reversed clips reverse each stream; a trimmed archive keeps
  the whole file when the trimmed copy would lose a sound track. Auto ducking, silences, sync by sound and noise
  learning read the stream the clip plays; a file's transcript listens to its voice streams.
- For the timeline: a stream clip's waveform is its own stream's (`waveform(for:of:completion:)`); label it with
  `audioStreams(of:)[i].label` ("Track 2 · Mic · mono"). Suggested clip menu: "Audio track" (pick a stream or
  "All"), "Merge audio tracks" / "Separate audio tracks"; a setting "Files with several audio tracks: each on its own
  / all in one clip" (`setAudioStreamLayout`), and the same choice when placing.

## Trim tools, marks and shuttle (Core: TrimTools.swift, Marks.swift, Shuttle.swift, Ducking.swift; engine: EditorModel+Trim.swift, EditorModel+Ducking.swift, PlayerEngine.swift)

Premiere-style editing. Every edit acts on whole link groups (see "Linked clips"), refuses clips on locked tracks
(`trackLocked`), keeps clips inside their media and lands on frames. A trim asked to go further than there is room
for goes as far as it can (a drag stops at the limit); when it can't move even one frame that way it throws
`EditError.noRoom` and nothing changes. Each model call is one undo step with the name in quotes; inside
`beginDrag()`/`endDrag(name)` a drag is one. Model calls return false when refused and (outside a drag) set
`message`.

```swift
// New EditError cases
case noRoom        // a trim tool can't go even one frame that way
case noEditPoint   // roll: no clip touches it on the right
case noMarks       // lift / extract / fit to fill without timeline marks

// Core (Project) – trims
@discardableResult mutating func roll(_ leftClipID: UUID, to time: Time) throws -> (left: Clip, right: Clip)
@discardableResult mutating func slip(_ clipID: UUID, by offset: Time) throws -> Clip          // timeline time × speed in the media
@discardableResult mutating func slip(_ clipID: UUID, toSourceStart: Time) throws -> Clip
@discardableResult mutating func slide(_ clipID: UUID, by offset: Time) throws -> Clip
@discardableResult mutating func slide(_ clipID: UUID, toStart: Time) throws -> Clip
@discardableResult mutating func rippleTrimStart(_ clipID: UUID, to time: Time) throws -> Clip  // clip keeps its start
@discardableResult mutating func rippleTrimEnd(_ clipID: UUID, to time: Time) throws -> Clip    // trimEnd(ripple: true) + noRoom
// ripple delete: remove(_:ripple: true) (already there)
func editPoints() -> [Time]                                    // every clip start and end, and 0
func editPoint(_ direction: EditDirection, from: Time) -> Time? // enum EditDirection { case next, previous }

// Core – timeline marks (saved in the project; nil = not set; on frames; out = where the marked part ENDS)
var inPoint: Time?;  var outPoint: Time?
var markedRange: TimeRange?        // in (or 0) to out (or the end); nil without marks. Export: ExportRange.range(markedRange!)
mutating func setInPoint(_ time: Time?)     // drops an out mark at or before it
mutating func setOutPoint(_ time: Time?)    // drops an in mark at or after it
mutating func clearInOut()
mutating func markClip(_ clipID: UUID) throws
@discardableResult mutating func lift(tracks: [UUID]? = nil) throws -> TimeRange     // nil: every unlocked track
@discardableResult mutating func extract(tracks: [UUID]? = nil) throws -> TimeRange  // and closes the gap

// Core – source marks (per media file, in its own time; video and sound files only)
var sourceMarks: [SourceMarks]     // struct SourceMarks { mediaID: UUID; inPoint: Time?; outPoint: Time? }
func sourceMarks(of mediaID: UUID) -> SourceMarks?
mutating func setSourceIn(_ mediaID: UUID, _ time: Time?) throws    // noSuchMedia, wrongTrackKind
mutating func setSourceOut(_ mediaID: UUID, _ time: Time?) throws
mutating func clearSourceMarks(_ mediaID: UUID)
func sourceRange(of mediaID: UUID) -> TimeRange?   // the marked part, all of it where unmarked
// Three-point edit. enum SourceEditMode { case insert, overwrite; var title: String }
@discardableResult mutating func sourceEdit(media: UUID, mode: SourceEditMode, at playhead: Time,
    videoTrack: UUID?, audioTrack: UUID?, fitToFill: Bool = false) throws -> [Clip]   // picture first

// Core – shuttle and ducking
enum ShuttleKey { case forward, backward, stop }
Shuttle.rate(after: Double, pressing: ShuttleKey) -> Double   // 1, 2, 4, 8; the other key turns round at 1×; K: 0
struct DuckingSettings { amount (dB, 12), threshold (dBFS, −30), hysteresis (dB, 6), hold (0.3 s), attack (0.25 s),
                         release (0.5 s), minimumSpeech (0.1 s); var duckedGain: Double }
@discardableResult mutating func autoDuck(dialogueTrack: UUID, musicTrack: UUID, waveforms: [UUID: Waveform],
    settings: DuckingSettings = DuckingSettings()) throws -> [TimeRange]   // the speech found
func trackLevels(_ trackID: UUID, waveforms: [UUID: Waveform], step: Time = Ducking.step) throws -> [Double]  // dB
Ducking.speechRegions(levels:start:step:settings:frameRate:) -> [TimeRange];  Ducking.gain(at:regions:settings:)
Waveform.peak(in: TimeRange) -> Float   // 0…1, from the finest level

// Engine (EditorModel)
@discardableResult func rollEdit(_ leftClipID: UUID, to: Time) -> Bool               // "Roll edit"
@discardableResult func slip(_ clipID: UUID, by: Time) -> Bool                       // "Slip"
@discardableResult func slip(_ clipID: UUID, toSourceStart: Time) -> Bool
@discardableResult func slide(_ clipID: UUID, by: Time) -> Bool                      // "Slide"
@discardableResult func slide(_ clipID: UUID, toStart: Time) -> Bool
@discardableResult func rippleTrimStart(_ clipID: UUID, to: Time) -> Bool            // "Ripple trim"
@discardableResult func rippleTrimEnd(_ clipID: UUID, to: Time) -> Bool
func deleteSelection(ripple: true)                                                   // "Ripple delete" (already there)
var inPoint: Time?; var outPoint: Time?; var markedRange: TimeRange?
func markIn(); func markOut()               // at the playhead ("Mark in", "Mark out"); out includes the frame under it
func setInPoint(_: Time?); func setOutPoint(_: Time?); func clearInOut(); func markSelectedClip()   // "Mark clip"
func goToInPoint(); func goToOutPoint()
@discardableResult func lift(tracks: [UUID]? = nil) -> Bool       // "Lift"
@discardableResult func extract(tracks: [UUID]? = nil) -> Bool    // "Extract"; playhead to the in mark
func sourceMarks(of: UUID) -> SourceMarks?; func sourceRange(of: UUID) -> TimeRange?
func markSourceIn(_ mediaID: UUID, at: Time?); func markSourceOut(_ mediaID: UUID, at: Time?)   // out includes that frame
func clearSourceMarks(_ mediaID: UUID)
func defaultSourceTargets(for mediaID: UUID) -> (video: UUID?, audio: UUID?)
@discardableResult func insertSource(_ mediaID: UUID, videoTrack: UUID?, audioTrack: UUID?) -> Bool     // "Insert"
@discardableResult func overwriteSource(_ mediaID: UUID, videoTrack: UUID?, audioTrack: UUID?) -> Bool  // "Overwrite"
@discardableResult func fitToFill(_ mediaID: UUID, videoTrack: UUID?, audioTrack: UUID?, mode: SourceEditMode = .overwrite) -> Bool
@discardableResult func insertSource(_ mediaID: UUID) -> Bool; @discardableResult func overwriteSource(_ mediaID: UUID) -> Bool
func shuttle(_ key: ShuttleKey); var shuttleRate: Double          // 0 stopped, negative backward
func stepFrame(_ frames: Int); func jumpToEdit(_ direction: EditDirection)
@MainActor @discardableResult func autoDuck(dialogueTrack: UUID, musicTrack: UUID,
    settings: DuckingSettings = DuckingSettings()) async -> Bool                    // "Auto duck"
// PlayerEngine: shuttle(_:), currentShuttleRate, @Published shuttleRate
```

- **Roll** moves the cut between a clip and the clip touching it on its right (`roll(leftClip, to:)`); both groups are
  trimmed, nothing else moves. **Slip** changes the media start, keeping place and length (`noRoom` for a picture
  or title). **Slide** moves the clip; clips touching it on either side get longer or shorter so nothing overlaps
  and no gap opens; where nothing touches it, it moves into the free space. **Ripple trim start** keeps the clip's
  start and moves what follows; **ripple trim end** is `trimEnd(ripple: true)`. Ripples move the tracks of linked
  clips along (sync lock). Keyframes are in source time, so they stay on their picture.
- **Lift / extract** cut clips at the marks on the chosen tracks (every unlocked one by default) and on the tracks of
  clips linked to what is cut, so groups stay together; refused (`trackLocked`) if one of those is locked. Marks are
  kept. Markers don't move.
- **Three-point edit**: where = the timeline in mark, else ending at the out mark, else the playhead. Length = the
  source marks (all of the file unmarked; pictures and titles `Project.stillDuration`); with timeline in AND out and
  no source out, the timeline's length. A video with sound given both tracks goes on both, linked; only a video
  track: the picture alone, muted; only an audio track: its sound alone. Insert pushes later clips (and their linked
  tracks) along and cuts a clip at the in point; overwrite replaces (a group cut on some of its tracks is unlinked,
  as for any overwrite). **Fit to fill** needs timeline in and out, and sets the speed (source length / timeline
  length; `outOfRange` outside 0.05…20). The model selects the new clip and puts the playhead at its end.
- **Shuttle**: L 1×, 2×, 4×, 8×; J the same backward; L while going backward (or J going forward) turns round at
  1×; K stops. Backward uses AVPlayer's reverse play when the item `canPlayReverse` (`canPlayFastReverse` beyond
  −1×), else the playhead steps back frame by frame at that speed (30 seeks a second). Above 2× forward only where
  `canPlayFastForward`. `play()` goes back to 1×.
- **Auto duck**: the dialogue track's level (waveform peaks of its media × clip volume, every 20 ms) is speech above
  `threshold`; it stays speech until below `threshold − hysteresis` for `hold`. Bits shorter than `minimumSpeech`
  are ignored, stretches closer than `attack + release` are joined. On each music clip the volume goes down by
  `amount` dB over `attack` before speech and back over `release` after; inside those windows the old volume curve
  is kept, lowered (as linear keyframes), and keyframes outside them aren't touched. The model waits for the
  waveforms, and says so when no speech was found.

## Speed ramps, reverse and freeze (Core: TimeRemap.swift; engine: TimeRemapRenderer.swift, ReverseProxy.swift, EditorModel+Speed.swift)

```swift
public struct SpeedKey: Hashable, Codable, Sendable {
    public var time: Time      // CLIP time: since the clip's start on the timeline
    public var speed: Double   // 0.05…20 (Project.speedRange)
    public var easing: Easing  // to the next key: .linear, .hold (jump at the next key), .easeIn (u²), .easeOut (u(2−u)),
                               // .easeInOut (S-curve), .cubicBezier (handles' y kept in 0…1 here: no overshoot; exact integral)
}
public enum SlowMotionQuality { case frameSampling, frameBlending, opticalFlow }   // .title
public enum SpeedRampPreset { case rampUp, rampDown, speedUpMiddle, slowMoHit }     // .title: "Ramp up"…
// On Clip:
public var speedRamp: [SpeedKey]?          // nil: one steady `speed` (the speed it goes back to when cleared)
public var reversed: Bool                  // plays its piece backwards; sourceStart is still the piece's earliest moment
public var freeze: Bool                    // a still of the frame at sourceStart, no sound
public var slowMotionQuality: SlowMotionQuality
public var isRemapped: Bool                // any of the three
public func speed(atClipTime: Time) -> Double            // for drawing the speed graph (0 for a still)
public var speedBounds: ClosedRange<Double>               // slowest…fastest inside the clip
public func sourceOffset(atClipTime: Time) -> Time        // the curve integrated from the clip's start
public func clipTime(atSourceOffset: Time) -> Time        // its inverse
public func timelineDuration(forSource: Time) -> Time
public func timelineTime(atSource: Time) -> Time          // where the clip shows a media moment (keyframes)
// sourceTime(at:) and sourceDuration follow ramps, reverse and freeze.
// On Project (each refused on locked tracks; pictures, titles and stills are left as they are):
public mutating func setSpeedRamp(_ clipID: UUID, _ keys: [SpeedKey]) throws -> Clip   // [] clears
public mutating func clearSpeedRamp(_ clipID: UUID) throws -> Clip
public mutating func applySpeedRampPreset(_ preset: SpeedRampPreset, to clipID: UUID, at time: Time? = nil) throws -> Clip
public mutating func setReversed(_ clipID: UUID, _ on: Bool) throws -> Clip
public mutating func setSlowMotionQuality(_ clipID: UUID, _ quality: SlowMotionQuality) throws
public mutating func freezeFrame(at time: Time, duration: Time, in clipID: UUID? = nil) throws -> Clip   // gives the still
```
EditorModel (selected clip, one undo step each, false when refused):
```swift
model.setSpeedRamp(_ keys: [SpeedKey]) -> Bool
model.applySpeedRampPreset(_ preset: SpeedRampPreset) -> Bool   // slow-mo hit: on the moment under the playhead
model.clearSpeedRamp() -> Bool
model.setReversed(_ on: Bool) -> Bool
model.freezeFrame(duration: Time = 2 s) -> Bool                 // at the playhead; selects the still
model.setSlowMotionQuality(_ quality: SlowMotionQuality) -> Bool
model.reverseProgress: ReverseProgress   // fraction 0…1, isRunning, mediaIDs: reversed copies being made
```
How it behaves:
- Key times are read on the clip as it plays now: `setSpeedRamp` pins each key to the picture under it, then
  gives it its new speed. The clip keeps the same piece of its media, so its length changes (later clips make
  room, as with `setSpeed`); the key you dragged stays on its picture. Keys outside the clip are kept (they still
  shape the curve, and come back when it is trimmed out again); before the first key the first key's speed holds,
  after the last the last one's. Keys less than half a frame apart count as one.
- Presets are times the clip's steady speed: ramp up 1×→3×, ramp down 3×→1×, speed up middle 1×→4×→1×, slow-mo
  hit 2.5× → 0.25× around the moment under the playhead (about a second of timeline slow) → 2.5×.
- `setSpeed` replaces a ramp with one steady speed. Split, trims, overwrite and frame-rate changes keep the curve
  on the same pictures. Effect, mask and clip keyframes stay in media time, so they follow the ramp and reverse.
- Linked clips (a video's picture and sound) always get the same ramp and direction: the sound speeds up and
  slows down with the picture, its pitch kept (spectral time-pitch), and plays backwards with a reversed picture.
  Linking needs the same ramp and direction too.
- A freeze frame cuts the clip at the playhead and puts in a still of that frame (`Clip.freeze`, same look,
  effects and position, no sound, not linked); everything after it moves later, the clip's sound too, so there is
  silence under the still. The still can be trimmed to any length; it takes no speed, ramp or reverse. Keyframes
  on it don't animate (it shows one moment of media time).
- Reverse: the engine plays a reversed copy of the file, made once in the background into the project's
  `Cache/Reversed` folder (picture as video, sound as plain samples). Until it is ready the preview steps
  backwards in held frames and is silent; an export waits for it.
- Slow motion below 1×: frame sampling repeats frames; frame blending mixes each media frame with the next by
  how near each is; optical flow moves both along their motion before mixing (slower to draw). A slowed clip
  shows each pair of media frames for several frames, and the next pair starts with this one's second frame, so
  optical flow keeps the last few small copies of source frames and motion fields (`SlowMotion.flowCache`, keyed
  by media, frame of the file played, picture size and drawing context) and makes each once.

Suggested screen (interface side): a speed graph under the selected clip, as Premiere's time remapping or
LumaFusion's speed keyframes. Draw `clip.speed(atClipTime:)` across the clip (a log scale 0.05…20 reads well,
1× as a line), with a diamond per key inside the clip (`clip.speedRamp`, `start + key.time`). Drag a diamond up
or down for its speed, sideways to move it, double-tap for its easing; tap the graph to add a key there; each
gesture is `beginDrag()` … `setSpeedRamp(keys)` … `endDrag("Speed ramp")`. A preset row (`SpeedRampPreset.allCases`),
"Reverse" and "Freeze frame" buttons, a slow-motion picker (`SlowMotionQuality.allCases`) and a small bar while
`reverseProgress.isRunning`. On the clip itself: show "−1×"-style badges for reversed clips and a still icon for
`clip.freeze`.

## Preview (App engine: PreviewQuality.swift, PlayerEngine.swift, Compositor.swift)
How large the preview draws and how smoothly it plays. Device settings, not saved in the project; export always
draws at the project's size and full quality.
```swift
enum PreviewQuality: String, CaseIterable, Identifiable { case full, half, quarter, auto; var title: String }
PreviewQuality.renderSize(project: CGSize, viewPixels: CGSize?) -> CGSize   // even sides, ≥16, never above the project
EditorModel.previewQuality: PreviewQuality       // get/set; saved in UserDefaults ("previewQuality"), default .auto
EditorModel.playbackStats: PlaybackStats         // refreshed once a second while playing; observe `model.player`
struct PlaybackStats { var framesPerSecond: Double; var averageRenderMilliseconds: Double
                       var droppedFrames: Int; var framesDrawn: Int    // dropped/drawn: since the drawing was last swapped
                       var slowestRenderMilliseconds: Double            // the slowest frame of the last second
                       var targetFramesPerSecond: Double }              // the rate wanted (project rate × shuttle speed)
model.editorSeek(_ time: Time)                   // a jump: always the exact frame
model.editorScrub(_ time: Time)                  // a finger dragging the playhead or timeline (see below)
```
- Playback overlay (suggested): `framesPerSecond` against `targetFramesPerSecond` (60 holds when they match),
  `slowestRenderMilliseconds` (above about 16 ms at 60 fps a stutter is likely) and `droppedFrames`.
- `editorScrub`: a seek that has to wait behind another (the finger moves faster than exact frames come) may show a
  frame up to a quarter of a second away, which long-GOP video (4K HEVC) finds much faster; when the drag slows or
  stops, the exact frame is shown. The playhead is always exact. A slow drag shows every frame exactly.
- An edit that only changes how clips are drawn or mixed (an effect, a look, colour, opacity, volume…, and its
  undo) swaps the player's drawing and mix in place (`PlayerEngine.update`), as a drag does: no new player item,
  no flash, no stall. Edits that move pieces of files in time load the new timeline.
- Every compositor draws with one of two shared Core Image contexts (`Compositor.previewContext`, and
  `finalContext` for export, the render cache and thumbnails), so a swapped drawing doesn't set up a new one.
- `.auto` draws about as many pixels as the preview view shows (`model.editorPreview` reports its size itself).
- Only the player's copy of the video composition gets the smaller `renderSize` (`PlayerEngine.previewQuality`,
  `setViewPixelSize(_:)`); `BuiltTimeline.videoComposition` keeps the project's size for export.
- The compositor prepares the next frame while the graphics chip draws the last one (up to
  `Compositor.framesInFlight` at once), hands a frame of one plain, unmoved clip at the render size straight on as
  decoded (`Compositor.plainLayer`, `passthroughFrame`; off with `Compositor.passesFramesThrough = false`), and only
  scales one plain clip that isn't.
- Frame timing per frame in the device log (category "frame-timing"): launch argument `-debugFrameTiming YES`.
- The video composition's `frameDuration` is the project's frame rate; `sourceTrackIDForFrameTiming` is left
  unset on purpose, so preview and export both run at the project's rate (the first video sets it).

### Observing the player without redrawing too much (for the interface)
```swift
model.player.clock: PlayheadClock          // ObservableObject; `time` at the display's rate (up to 120 Hz) while playing
model.player.$time                         // a publisher of every playhead change (as before)
model.player                               // ObservableObject: playing, duration, and the playhead at most 15×/s while
                                           // playing (`PlayerEngine.announcedTimesPerSecond`), every change when paused
model.performance                          // ObservableObject: `state` (PerformanceState) and `stats` (PlaybackStats)
model.performanceState: PerformanceState   // = model.performance.state
model.playbackStats: PlaybackStats         // = model.performance.stats (the player no longer announces them)
```
- A view that only needs to know roughly where the playhead is (keyframe buttons, overlays, the inspector) can keep
  observing `model.player`: it is redrawn at most 15 times a second while playing instead of 60–120. A view that
  moves with the playhead (a playhead line, a running timecode) observes `model.player.clock`, as small a view as
  possible. Large views (the editor, the timeline's SwiftUI parts) should observe neither.
- While playing, the playhead follows the player once per frame of the screen (a display link, up to 120 Hz on
  ProMotion), so a timeline scrolled from `$time` moves in step with the display. Info.plist has
  `CADisableMinimumFrameDurationOnPhone` so iPhones with ProMotion get 120 Hz too.

### Nothing reloads the preview while it plays
- Background work never replaces the player's timeline while it plays: file details read after opening
  (`amendWithoutUndo`), a proxy or reversed copy that became ready (`reloadPreview`, `rebuildPlayer`), render
  cache files. The rebuild waits until playing stops. The user's own edits still show at once.
- A new preview size from the view (a panel or window being moved or resized) is applied only when it differs from
  the drawn one by more than 8 % a side (`PlayerEngine.sizeSlack`), and while playing only once playing stops.
- The render cache doesn't render while the preview plays (it shares the decoders and the graphics chip), and the
  projects list picture (`ProjectThumbnailer`) waits until playing stops.

### Adaptive Automatic quality (Core: AdaptivePreview.swift; engine: PerformanceMonitor.swift)
- With `.auto`, `AdaptivePreviewPolicy` draws the preview smaller in levels (1, 0.75, 0.5, 0.375 of the usual
  automatic size; never under a quarter of the project's size) when about a second of playing drops frames (more
  than one a second, or under 90 % of the wanted rate) or takes longer than a frame's time on average. It goes up
  one level after 8 s of calm playing with room to spare (under 55 % of a frame's time, nothing dropped); a raise
  taken back within 20 s doubles that wait, up to 64 s, so a borderline timeline settles instead of switching.
  Measurements in the 1.5 s after a change or a start of playing are left out. Only at normal speed (not J/K/L).
- Lowering applies at once, also while playing; raising waits until playing stops (a new drawing restarts the
  picture). A size the user chose (Full, Half, Quarter) is never changed.
- Device conditions set a lowest level: heat serious → 1, critical → 2; Low Power Mode → 1; a memory warning → 1
  for 30 s. While the device is serious or critical, background work waits (`BackgroundWork.shared`): timeline
  thumbnails, waveforms, analysis (Vision frame reading, sound for beats/sync/silence) and the render cache.
- A memory warning empties the caches: drawn titles and graphics, decoded stills and animated frames, background
  removal masks, timeline thumbnails, the analysis sound, the render cache's kept unit plan.
- In-memory caches are sized by the device's memory (`CacheBudget.forDevice`, together about an eighth of it):
  stills 64–384 MB, animated frames 32–192 MB, titles 32–128 MB, graphics 24–96 MB, thumbnails 24–96 MB (by bytes
  now, not only by count), analysis sound 48–192 MB.
```swift
struct PerformanceState { var isAutomatic: Bool; var level: Int; var scale: Double
                          var reason: AdaptivePreviewPolicy.Reason   // .none, .droppedFrames, .slowFrames, .recovered,
                                                                    // .heat, .lowPower, .memory, .conditionsEased
                          var changedAt: Date?; var heat: DeviceHeat; var lowPowerMode: Bool
                          var backgroundWorkPaused: Bool
                          var summary: String? }   // "Preview at 75%: device hot"; nil when there's nothing to say
```
- Suggested indicator (interface side): a small badge over the preview when `summary` isn't nil, observing only
  `model.performance`.
- Device log category "performance": each level change and timeline builds over 8 ms.

### Building the timeline during a drag
- `CompositionBuilder.build` for the drag preview (a slider or gesture changing how clips draw, about 30 times a
  second) runs off the main thread on a serial queue, one at a time; the newest state is built when one finishes,
  and a result is dropped if a build on the main thread happened since (`buildGeneration`: the drag ended, an
  undo). Every other build stays on the main thread, so the player has the new timeline as soon as an edit
  returns (the screens and tests rely on that); `model.performance.lastBuildMilliseconds` and the log show how
  long they take.

## Render cache (Core: RenderCachePlan.swift; engine: RenderCache/, EditorModel+RenderCache.swift)
Like Premiere's "Render In to Out": heavy stretches are drawn ahead of time, in the background, into small video
files that the preview then plays as one plain picture. Export never uses them (it always draws everything).
```swift
// Core
enum RenderStatus { case none, unrendered, rendering, rendered }        // none: light, plays live; unrendered: red
struct RenderBarSegment { var range: TimeRange; var status: RenderStatus }
struct RenderCacheSettings { width, height, maxUnitDuration (5 s), salt; static fileSize(projectWidth:projectHeight:scale:maxLongSide:) }
struct RenderUnit { range, hash (64 hex), cost, isEmpty; var needsRender: Bool; func status(rendered:rendering:) }
RenderCachePlan.units(project, settings:hashing:) -> [RenderUnit]      // every segment, cut every 5 s from its start; gaps whole
RenderCachePlan.hash(segment, range:in:settings:) / cost(segment, in:) / renderThreshold (4)
RenderCachePlan.bar(units, rendered:rendering:) / queue(units, playhead:rendered:within:all:) / evictions(files, limit:keep:)

// EditorModel (observe `model.renderCache` for changes)
model.renderStatus: [RenderBarSegment]          // the coloured bar over the timeline, no holes, in time order
model.renderInToOut()                           // heavy units between the in and out marks (whole timeline if unset)
model.renderAll()                               // every unit with a picture, light ones too
model.stopRendering()
model.autoRender: AutoRender                    // .off (default) or .whenIdle; device setting "renderCacheAuto"
model.renderProgress: (range: TimeRange, progress: Double)?
model.deleteRenderFiles()
model.renderFilesBytes / model.allRenderFilesBytes: Int64
model.renderCacheLimit: Int64                   // all projects together; default 5 GB ("renderCacheLimitGB")
model.renderCache.waiting: Int                  // units asked for (or wanted when idle) not rendered yet
```
- Units: each render segment (the same clips on screen), longer ones cut every 5 s counted from the segment's
  start. A unit's hash is SHA-256 of everything that decides its picture: its layers in order with their clips'
  settings (effects, colour, look and grade, masks, transform and fit, opacity, blend mode, stabilisation, slow
  motion, reverse, freeze, title and graphic), the keyframes that shape its values (those inside it in media time,
  two frames either side, and the nearest one beyond on each side), the played transition, which media and which
  part of it, the project's size and frame rate, the files' size and a salt (renderer version + app build). Left
  out: clip, effect and mask ids, sound (volume, mute, audio effects, volume keyframes), names, markers, marks.
- Times are counted from the unit's start, so a stretch that moves (a ripple, a move by whole frames) keeps its
  hash and its file; a plain video's start and end don't count either (only its media time at the unit's start
  and its speed), so a razor cut or a trim elsewhere in the clip keeps its other units. Fades, titles, graphics,
  compound clips, moving pictures and remapped clips keep their start (and length) in the hash. A unit with a
  transition is tied to its place on the timeline (some transitions draw by the timeline's time).
- Cost (one plain video = 1): background removal +6, motion blur quality 1/2/3 +1.5/+4/+8, optical-flow slow
  motion +6 (frame blending +1.5), stabilisation +3, each layer 1 (picture 0.3, title 0.5), transitions, colour,
  masks and blend modes a little. `needsRender` from 4: those are red when not rendered.
- Files: `Library/Caches/Render/<project id>/<hash>.mov` (written as `<hash>.partial.mov`, renamed when done), at
  the preview quality's size (full: the project's, long side at most 1920; half and automatic: half; quarter: a
  quarter), HEVC (H.264 where the device can't), picture only, a key frame every half second, no reordering.
  Rendered from the original files at export quality (`CompositionBuilder.build` with no resolver) by the export
  renderer (`ExportRenderer`, AVAssetReaderVideoCompositionOutput into AVAssetWriter) over the unit's stretch.
  Least recently used files (any project) go past the limit, never the open project's current units.
- Order: the unit under the playhead, then those ahead by distance, then those behind; one unit at a time; a
  hash once. It pauses while a drag goes on, while the preview plays (any stretch), in the background
  and when the device is hot; an export cancels it (it starts again after). `.whenIdle` starts 3 s after the last
  edit or play, never in Low Power Mode. A unit that failed isn't tried again until asked or the project reopens.
- Playing: the player's `MediaResolver` carries `rendered` (`EditorModel.previewMedia`). `CompositionBuilder`
  then puts each rendered file on one extra video track at its unit's place and draws that stretch as that track
  alone, one plain layer stretched to the frame (`RenderSubstitution`; the compositor's plain path). The clips'
  tracks and all the sound stay as they are; frames there no longer ask for the clips' tracks, so they aren't
  decoded. A file more than two frames off its unit's length is never played. A new file reaches the player
  when it isn't playing or being dragged (`rebuildPlayer`). During a drag the files keep their places (so the live
  preview can still swap the drawing in) and only units whose hash is unchanged are played from them.

## Projects home screen (Core: ProjectSummary.swift, ProjectSettingsChange.swift; engine: AppSession.swift, ProjectStore.swift, ProjectThumbnailer.swift, EditorModel+Project.swift)
The app starts on the projects list; the editor shows while a project is open. One object holds both:
```swift
final class AppSession: ObservableObject                      // main thread
    static func launch(demo: Bool) async -> AppSession       // nothing open; with -demo the sample project is open
    let store: ProjectStore
    @Published private(set) var current: EditorModel?        // nil: show the list; else EditorView(model: current)
    var lastProjectID: UUID?                                 // the project open last time (for "Continue"), never opened by itself
    func openProject(_ id: UUID) throws -> EditorModel       // closes the one open before
    func newProject(name: String, settings: ProjectSettings) throws -> EditorModel   // creates and opens
    func closeProject()                                      // saves, stops playing, makes the picture, lets go of the player
    func duplicateProject(_ id: UUID) throws -> ProjectSummary   // "<name> copy", media included, listed first
    func renameProject(_ id: UUID, to name: String) throws   // ProjectStore.Failure.noName for a blank name
    func deleteProject(_ id: UUID) -> Bool                   // for good: ask the user first; false if it is still there
    func appDidEnterBackground()                             // called by the session itself; saves the open project

ProjectStore
    @Published private(set) var summaries: [ProjectSummary] // the list, newest first (by `modified`)
    func summary(_ id: UUID) -> ProjectSummary?
    func reload()
    @Published private(set) var projects: [Project]         // old, full projects: goes once the screens use `summaries`

public struct ProjectSummary: Identifiable, Hashable        // Core
    id, name, created: Date, modified: Date, duration: Time, settings: ProjectSettings (width, height, frameRate),
    clipCount: Int, thumbnailURL: URL?, thumbnailDate: Date?
```
- The picture is `thumbnailURL` (a JPEG about 480 pixels wide), nil while there is none (an empty project): draw a
  placeholder then. It is made about 2 s after a save, from the frame at the playhead (1 s in when the playhead is
  at the start), with effects; `thumbnailDate` changes when a new one is written, so key the image on it.
  Load it off the main thread.
- Saving is automatic: a second after the last edit (a drag saves at its end), on closing, and when the app goes to
  the background. There is no save button.
- Project settings after creation, one undo step: `model.setProjectSettings(width:height:frameRate:) -> Bool` (nil
  keeps that value; false for a size that isn't positive). A new frame rate moves every clip and marker to its
  frames (`Project.changeSettings(size:rate:)`), so an old 30 fps project can become 60. Rename the open project with
  `model.renameProject(_:)` (one undo step) or `session.renameProject`.
- Switching the screens over: the app's root holds `@State private var session: AppSession?`, set in its `.task`
  from `await AppSession.launch(demo: ProcessInfo.processInfo.arguments.contains("-demo"))`, observes it (a child
  view with `@ObservedObject var session`) and shows the list when
  `session.current` is nil, else `EditorView(model: session.current!)`, whose "Projects" button calls
  `session.closeProject()`. The list reads `session.store.summaries` and calls the session's methods above.
  Until then the old way still works (`EditorModel.initialEditor(demo:)`, `model.store.projects`,
  `EditorModel(project:store:)`).

- The list on `EditorModel` (EditorModel+ProjectHome.swift), for any project on the device, open or not:
  `projectModifiedDate(_ id:) -> Date?` (the summary's `modified`), `duplicateProject(_ id:) async throws -> Project`
  (saves this model's project first when it is the one copied; returns the copy, not opened) and
  `projectThumbnail(_ id:size:) async -> UIImage?` (`thumbnail.jpg` shrunk to `size` in points off the main thread;
  without one, the first video or picture clip's frame, also for a closed project).

## Importing other editors' projects (Core: Import/; engine: EditorModel+Import.swift, EditorModel+ProjectImport.swift)
```swift
@MainActor func previewProjectImport(from url: URL, frameRate: FrameRate?) async throws -> ImportedProject
@MainActor func relinkMatchingFiles(in folder: URL, names: [UUID: String]) async throws -> [String]
@MainActor func relink(mediaID: UUID, to url: URL) async -> [String]?   // one file; nil with `message` set
```
- `previewProjectImport` reads the file (security-scoped is fine; an `.fcpxmld` folder's `Info.fcpxml`) and parses
  it off the main thread; nothing is saved. `frameRate` only counts for an EDL. Errors are `EditorCore.ImportError`.
- `relinkMatchingFiles` searches the folder and the folders in it (8 deep, at most 50 000 files) for each media
  id's file name, ignoring case and, when the full name isn't there, the extension; it keeps the folder's access
  open while it relinks each match through `relink(mediaID:to:)` (which copies the file into the project). It
  returns notes: clips changed to fit, files that couldn't be used (instead of `message`), names several files
  matched. Ids already linked are skipped; how many were linked is what `unlinkedMedia` no longer lists.

## Exporting for other editors (Core: Exchange/; engine: EditorModel+ExchangeExport.swift)
```swift
enum ExchangeFormat { case fcpxml, xmeml, edl }      // title, fileExtension, actionID, init?(actionID:)
struct OtherEditorExport { let url: URL; let format: ExchangeFormat; let warnings: [String] }
@MainActor func exportForOtherEditor(format: ExchangeFormat, includeMedia: ArchiveMediaMode = .all,
                                     handle: Time = 1 s, mediaBaseURL: URL? = nil,
                                     progress: (Double) -> Void) async throws -> OtherEditorExport
// Core, for tests and the Windows app
ExchangeExporter.export(_ project: Project, format:, options: ExchangeOptions) -> ExchangeExport   // data, fileName, media, warnings
ExchangePackage.writeZip(_:files:to:options:codec:progress:) / writeFolder(_:files:in:options:)
```
- The reverse of importing: the main timeline (nested sequences as compound clips) as FCPXML 1.10 (Final Cut Pro
  10.6+, DaVinci Resolve), Final Cut Pro 7 XML version 4 (Premiere Pro, Resolve) or a CMX 3600 EDL. Saves first.
- With media (`.all`, or `.trimmed`: the used part of each video and sound file plus `handle`, cut without
  re-encoding like a trimmed archive, the clips moved to match) the result is a zip in the temporary folder holding
  one folder: `<Name>/<Name>.fcpxml` and `<Name>/Media/<file>`, each file named after its media ("Beach.mov",
  unique, safe on any computer). Paths in the file are relative (`Media/Beach.mov`); with `mediaBaseURL` they are
  absolute file URLs there instead. `.none` gives the file alone. Share it with a share sheet (AirDrop to a Mac).
  Final Cut Pro may ask to relink relative paths: point it at the `Media` folder.
- Show `warnings` after the export: what the other editor won't get, grouped by kind with the clips
  ("Effects aren't in the file (“Beach”, “City” and 2 more).") and media notes (files missing, kept whole).
- Actions (category File, `effect: .interface`, opening the sheet with the format chosen): `file.exportFCPXML`,
  `file.exportPremiereXML`, `file.exportEDL` (`ExchangeFormat(actionID:)`).

What each file holds:

| | FCPXML | Premiere XML | EDL |
|---|---|---|---|
| Tracks | V1 the primary storyline (gaps between clips); other tracks connected clips, or connected storylines where clips touch or fade, on lanes above (video) and below (sound) | every track | V1 and A1–A4 |
| Timing | exact fractions of a second, whole frames on the timeline ("1001/30000s" steps at 29.97, drop-frame `tcFormat`) | frames at `timebase` + `ntsc` | timecodes from 01:00:00:00 (`;` drop frame at 29.97/59.94) |
| Picture and sound | one clip when the linked sound matches the picture, else `srcEnable` video / audio | separate clips with `link`s | separate events |
| Speed | `timeMap` (reverse and freeze frames too; a ramp as about four straight pieces a second) | Time Remap (average speed, reverse) | `M2` (average speed) |
| Transitions | `transition` with Cross Dissolve centred on the cut | `transitionitem` centred, clip edges −1 | `D` (wipes `W001`) |
| Fades | transitions from and to an empty spot; next to a touching clip, `fadeIn`/`fadeOut` on opacity and volume | transition items `start-black`/`end-black` | dissolves from and to `BL` |
| Opacity, volume | `adjust-blend`, `adjust-volume` (dB), with linear keyframes | Opacity, Audio Levels filters with keyframes | – |
| Position, size, turn | `adjust-transform`; fill and original size as `adjust-conform` | Basic Motion | – |
| Titles | Basic Title with font, size, colour, alignment, outline, shadow | Text generator | – |
| Compound clips | `ref-clip` of a `media` sequence (a multicam clip: its angle in use) | nested `sequence` (described once) | one source |
| Markers | on the storyline (orange: chapter markers, red/green: to-dos) | sequence markers | `* LOC:` comments |

Not representable, so listed in `warnings`: effects, colour adjustments and grades, masks, blend modes,
stabilisation, sound effects, graphics' shapes, adjustment layers, title animations, boxes and highlights,
keyframes of size, position and turn, curved keyframes (written straight), track pan, the master volume, and for
Premiere and EDL speed ramps (average speed) and freeze frames; for an EDL also everything off the first video
track and the first four audio tracks. Transitions other than cross dissolves (and dips and wipes where the format
has them) are written as cross dissolves, keeping their names in FCPXML. Hidden tracks and muted clips are disabled
clips in FCPXML, disabled tracks and clips in Premiere XML.

Every format reads back with this app's own importers to the same clips and timings (round-trip tests in
`ExchangeExportTests`, at 23.976, 24, 25, 29.97 and 59.94).

## Project archives, versions and recovery (Core: Archive/Zip.swift, Archive/ProjectArchive.swift, Archive/Versions.swift; engine: Archive/, AppSession+Archive.swift, EditorModel+Archive.swift, EditorModel+Versions.swift)
### Archives: one `.destinova` file per project
A `.destinova` file is an ordinary zip (any unzip tool and the Windows app can read it): `manifest.json`
(`ArchiveManifest`: format, `kind: "destinova.project-archive"`, creator, project id/name/format/duration, media mode,
handle, and per media item its archived file name, original file name, `sourceOffset`, `duration`, `byteCount`; ISO
8601 dates, times in flicks), `project.json`, `thumbnail.jpg`, `Media/…`, `LUTs/…`, `Transcripts/…`, `Analysis/…`.
Never in it: `summary.json`, `Waveforms/`, `Cache/`, `Versions/`, `removed-media.json`, proxies. Media files are
stored (not deflated: they are compressed already); the small files are deflated. ZIP64 above 4 GB.
```swift
struct ArchiveOptions { var media: ArchiveMediaMode = .all; var handle: Time = 1 s }   // .all, .trimmed, .none (title for a picker)
struct ArchiveExport { let url: URL; let manifest: ArchiveManifest; let notes: [String] }
struct ArchiveImport { let projectID: UUID; let name: String; let unlinked: [MediaItem]; let notes: [String] }

// AppSession (the projects list)
func exportArchive(_ id: UUID, options: ArchiveOptions, progress: (Double) -> Void) async throws -> ArchiveExport
func importArchive(url: URL, progress: (Double) -> Void) async throws -> ArchiveImport   // the document-type hook
func archiveManifest(url: URL) throws -> ArchiveManifest                              // peek, without unpacking
// EditorModel (the open project)
func exportArchive(options: ArchiveOptions, progress: (Double) -> Void) async throws -> ArchiveExport
var mediaWithoutFiles: [MediaItem]
ProjectArchiver.contentType: UTType                                                    // for ShareLink, fileImporter, drops
```
- Export saves first and writes into the temporary folder (`tmp/Archives/<name>.destinova`, the last one only).
  Share it with a share sheet (AirDrop, Mail, Files) or `fileExporter`. Show `notes` (files missing, media kept whole).
  Errors are `ArchiveFailure` (readable text) or `CancellationError` (the task was cancelled).
- `.trimmed` keeps one stretch of each video and sound file: from the first to the last frame any clip on any timeline
  (nested and multicam included) uses, plus `handle` either side, cut without re-encoding (passthrough). Where that
  isn't possible the whole file goes in. Clips, stabilisation ranges, source marks, transcripts and stabilisation
  analyses move with the cut (`Project.trimmingMedia`), so every clip shows the same frames; media no clip uses is
  left out. Pictures always go whole. `.none` sends the project only: the other side relinks.
- Import makes a new project with a new id (the same file opened twice gives two projects), listed first, not
  opened. Media whose file isn't in the archive is unlinked: `result.unlinked`; relink it in the editor with the
  existing `relinkMatchingFiles` / `relink`. Wire it in the app's root (ChatGPT's side):
  `.onOpenURL { url in Task { try await session.importArchive(url: url) } }` for AirDrop and "Open in" from Files,
  and `fileImporter(allowedContentTypes: [ProjectArchiver.contentType])` for an "Import project" button.
- App/project.yml declares the exported type `com.destinova.studio.project` (extension `destinova`, conforms to
  `public.data`) and a document type the app owns, through a generated Info.plist (`App/Generated/`, not in git).
- Collect files: there is nothing to collect. Every file the app imports is copied into the project's `Media/`
  folder, so a project never points at files outside it. The only files a project can lack are unlinked ones (from
  another editor's project or an archive without media) and ones that went missing: `model.mediaWithoutFiles`.

### Versions
```swift
model.versions: [ProjectVersion]        // newest first; observe model.versionKeeper
model.saveVersion(name: String) -> ProjectVersion?          // "Save version"; blank name: "Version N"; taken names get " 2"
model.restoreVersion(_ version: ProjectVersion, asCopy: Bool) async throws -> UUID
model.renameVersion(_ id: UUID, to: String) -> Bool; model.deleteVersion(_ id: UUID)
model.snapshotBefore(_ operation: String)                  // engine use: "Before <operation>"
struct ProjectVersion { id, name, kind: VersionKind (.automatic, .beforeOperation, .manual), created: Date,
                        projectName, duration: Time, clipCount, byteCount, isPinned }
```
- Kept in the project's folder: `Versions/<id>.json` (a project file as saved) and `Versions/index.json`
  (`VersionIndex`). Not shared in archives, not copied into a duplicate made from a version.
- Automatic: on a save, when the last version is 5 minutes old and the project changed (so only while editing).
  Before risky operations: nest, remove unused media, normalise loudness, relink media, a frame-rate change,
  restoring a version. The newest 50 automatic and before-operation versions are kept (and none older than 60
  days); named versions (`.manual`, or any renamed one) are kept until deleted. An unchanged project isn't kept twice.
- Restore in place is one undo step ("Restore version"), with the project as it was saved as a version first; it
  goes back to the main timeline and clears the selection. As a copy: a new project "<name> (<version name>)" with
  this project's media, not opened; the id is returned to open it. Media whose files were removed since (remove
  unused media deletes files once the project is closed) comes back unlinked, and `message` says so.
- Suggested screen: a "Versions" list (name, date, clip count, length) with Save version, and per row Restore,
  Restore as copy, Rename, Delete.

### Crash recovery
```swift
session.recoveries: [ProjectRecovery]          // @Published; filled shortly after launch
struct ProjectRecovery { id, name: String?, health: ProjectFileHealth (.damaged, .missing), version: ProjectVersion?, canRecover }
session.recover(_:) throws -> UUID             // then openProject(id)
session.dismissRecovery(_:)
```
- Saves are atomic (each file is written beside the old one and swapped in), so a damaged project file should be
  rare. At launch the session reads every project file in the background; one that doesn't read as a project (or
  is missing while versions exist) is listed with the newest version that does read. A project written by a newer
  app is not damaged and never listed. Recovering moves the bad file aside as `project.damaged-<date>.json` in the
  same folder and writes the version as the project. Show an alert or a banner on the projects list when
  `recoveries` isn't empty.

### iCloud Drive
```swift
session.cloudArchivesAvailable() async -> Bool
session.saveArchiveToCloud(_ id: UUID, options:, progress:) async throws -> URL
session.cloudArchives() async -> [CloudArchives.Item]      // name, isDownloaded, byteCount, modified
session.importCloudArchive(_ item:, progress:) async throws -> ArchiveImport
```
A "Destinova Studio" folder in iCloud Drive for archives only (live projects stay on the device).
`cloudArchivesAvailable()` is false when the person isn't signed in to iCloud (or has iCloud Drive off); hide
these then. The owner turned iCloud on for `com.destinovacall.editor` and made the container
`iCloud.com.destinovacall.editor` (Dec 15, 2026); App/project.yml writes the entitlements
(`Generated/Editor.entitlements`: container ids, CloudDocuments, Production environment). The folder appears in
iCloud Drive from the first build with them (NSUbiquitousContainers is in the Info.plist).

## Paste and drop media (engine: MediaTransfer.swift, EditorModel+Paste.swift)

A GIF or picture copied in Safari, Discord, Messages or Photos, a video copied in Files or Photos, or any of them
dragged in from another app in Split View or Slide Over, goes straight into the project: no saving to Photos first.

```swift
model.canPasteMedia: Bool                         // cheap, no prompt: only looks at the clipboard's kinds
model.canPasteMedia(from: UIPasteboard) -> Bool
@MainActor func pasteMedia(from: UIPasteboard = .general) async -> [UUID]   // reads the clipboard (see below)
@MainActor func pasteMedia(_ providers: [NSItemProvider]) async -> [UUID]   // from UIPasteControl / PasteButton
@MainActor func importDropped(_ providers: [NSItemProvider], at time: Time?, track: UUID?) async -> [UUID]
model.pasteProgress: GalleryImportProgress        // isRunning, fraction, current, total (as model.galleryImport)
EditorModel.pasteableTypeIdentifiers: [String]    // UIPasteConfiguration(acceptableTypeIdentifiers:), .onDrop(of:)
EditorModel.acceptedMediaTypes: [UTType]          // PasteButton(supportedContentTypes:), dropDestination
```
- All three give the new media items' ids, in order, and put them on the timeline as one undo step ("Add media"),
  as any import: a video's sound on an audio track linked to it, the project's fit, and an empty project takes the
  first video's frame rate. Paste goes at the playhead; a drop at `time` on `track` (snapped to a frame); with nil,
  at the playhead on the first unlocked tracks. A track that is locked or of the wrong kind (a picture dropped on
  an audio track) is passed over for the first that takes it. Several items follow one another.
- Each item is read in its best form: an animated GIF as its own bytes (it keeps moving), then APNG and WebP, PNG
  (transparency kept), HEIC, JPEG, movies (QuickTime, MPEG-4), sound, a file link (the Files app), a web link (only
  pictures, videos and sound, at most 1 GB, the server's type checked first), and last a picture the system draws
  (a TIFF; animation lost). A still that comes with a link to a GIF or video tries the link first.
- Names: the item's own when it has one ("IMG_0042", a file's name), else "Pasted GIF 1", "Pasted picture 2",
  "Pasted video 1", "Pasted sound 1" ("Dropped …" for drops), the next number not taken.
- `message`: "Nothing to paste." (empty clipboard), "Nothing to paste: what is copied isn't a picture, video or
  sound.", "Couldn't paste it: it is larger than 1 GB.", "…: the link doesn't lead to a picture, video or sound."
  A file the importer can't read says so itself.
- Action `media.paste` ⌘V (title "Paste"): pastes copied clips when the clipboard has some, else media
  (`model.paste()`; "Copy, paste and group clips").

**The "Allow Paste" prompt.** iOS asks the user the first time the app reads another app's clipboard on its own
(`itemProviders`, `image`, `string`…). Looking at the kinds (`hasImages`, `hasURLs`, `types`,
`contains(pasteboardTypes:)`, `detectPatterns`) asks nothing, and neither does a paste the user starts through the
system: `UIPasteControl`, SwiftUI's `PasteButton`, the Edit menu's Paste or the ⌘V that goes to `paste(_:)`. The
screens paste through those.

### Suggested interface (ChatGPT's side)
- **Paste buttons:** a `UIPasteControl` (iOS 16+; SwiftUI: `PasteButton(supportedContentTypes:
  EditorModel.acceptedMediaTypes) { providers in Task { await model.pasteMedia(providers) } }`) in the media panel
  and on the timeline toolbar. It shows only when the clipboard has something it takes, and never prompts. A
  UIKit control's target sets `pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers:
  EditorModel.pasteableTypeIdentifiers)` and answers `paste(itemProviders:)` with `model.pasteMedia(_:)`.
- **⌘V:** `model.keyCommands(action:)` gives `media.paste` the standard `paste(_:)` selector, not the one passed
  in. The editor's view controller sets the `pasteConfiguration` above and overrides `paste(itemProviders:)` (or
  `paste(_:)` calling `model.pasteMedia()`), and `canPerformAction(_:withSender:)` returns `model.canPasteMedia`
  for it. Leave it out while a text field is first responder, so text pastes there. `handleKeyPress` and the
  command palette read the clipboard themselves, so iOS may ask the first time.
- **Drop targets:** the timeline (`.onDrop(of: EditorModel.acceptedMediaTypes, …)` or a `UIDropInteraction`)
  works out the time and track under the finger and calls `model.importDropped(providers, at: time, track: id)`;
  the media panel and the preview call it with `at: nil, track: nil`. Show where it will land while hovering.
- **Progress:** while `model.pasteProgress.isRunning`, a small bar (`fraction`) and "Pasting 2 of 3"; a web link
  can take a while to download. Show `model.message` as for any import.

## Copy, paste and group clips (Core: Clipboard.swift, Attributes.swift, Groups.swift; engine: EditorModel+Clipboard.swift)

Clips copy, cut and paste as in Premiere, also between projects (the media files come along), and clips can be
grouped so they select, move, trim and delete together.

### Selection
`model.selection` is still the inspector's clip; `model.selectedClipIDs` the clips chosen with it (Shift-tap,
marquee). What actions work on is `model.selectedIDs`: both, with their linked and grouped clips, in timeline order.
```swift
model.select(id)                       // a tap: it alone (nil: nothing)
model.select(id, extending: true)      // Shift/⌘-tap: adds it, or takes it (and its group) out
model.select([ids])                    // a marquee; model.selectAll()
model.isSelected(id), model.selectedIDs, model.hasSelection
```
Setting `selection` by hand still works: a clip not among the chosen ones becomes the only one.
`edit.delete`/`edit.rippleDelete` take everything selected (one clip as before; several:
`Project.remove(clips:ripple:)`, whose ripple closes only gaps that are empty on every track the clips were on).
`sequence.nest` nests everything selected.

### Copy, cut, paste, duplicate
```swift
model.copySelection(to: .general) -> Bool       // ⌘C   model.cutSelection() ⌘X ("Cut", leaves a gap)
model.canPaste: Bool            // clips or media on the clipboard; looks at the kinds only: no prompt
model.canPasteClips: Bool
@MainActor model.paste() async -> Bool          // ⌘V: clips when copied clips are there, else media
@MainActor model.pasteClips(board?, insert: false, at: time?, videoTrack: id?, audioTrack: id?) async -> Bool
model.duplicateSelection() -> Bool              // ⇧⌘D: copies right after them, later clips move along
model.duplicateClips(ids, to: start, videoTracks: 0, audioTracks: 0, mode: .overwrite) -> Bool  // Option-drag
model.dragItemProvider() -> NSItemProvider?     // the selection, to drag into another window
model.clipboard(in: providers) async -> ClipClipboard?
```
- Paste goes at the playhead (or `at`), onto the targeted tracks (`videoTrack`/`audioTrack`, else the tracks they
  were copied from, by number): clips keep their gaps and track layout; missing tracks are added; a locked track
  refuses. ⌘V overwrites what is there ("Paste"); ⇧⌘V inserts: a clip under the paste point is cut there and later
  clips move along on the tracks pasted onto (and the tracks linked to them) ("Paste insert"). The pasted clips are selected and the playhead goes to their end, so pasting again lays them one
  after another. Links, groups (as new groups), transitions between copied clips, effects, keyframes, nested
  sequences and multicam angles come along with new ids.
- From another project: the media files, imported looks and stabilisation analyses are copied into this project
  first (off the main thread). A file that can't be found comes in unlinked, with `message`, to relink.
- Another frame rate: clip ends snap to this project's frames.
- Clipboard: `UIPasteboard.general` with the type `com.destinova.studio.clips` (a versioned JSON `ClipClipboard`,
  `localOnly`, declared in Info.plist by project.yml), plus a copy in memory. A newer format is refused with a
  message. `Project.copy(clips:)`, `paste(_:at:videoTrack:audioTrack:mode:)`, `duplicate(clips:to:…)` in Core do
  the work.
- Drops: `importDropped` and `pasteMedia(_ providers)` take clips too (`EditorModel.acceptedMediaTypes` lists the
  clip type first).

### Paste attributes (⌥⌘V) and Remove attributes
```swift
ClipAttributes: .motion .opacity .effects .color .speed .volume .audioEffects .masks .titleStyle .fades
ClipAttributes.named: [(ClipAttributes, String)]   // rows for the dialog, in order, with titles
model.clipboardAttributes: ClipAttributes          // what the copied clip has set (tick these by default)
model.pasteAttributes(_:) -> Bool                  // onto every selected clip ("Paste attributes")
model.selectionAttributes: ClipAttributes          // what the selected clips have set
model.removeAttributes(_:) -> Bool                 // back to defaults ("Remove attributes")
project.attributesApplicable(to: id)               // grey out what a clip can't take (no motion on sound)
```
The copied primary clip (the inspector's clip when copying) gives the picture attributes, its linked sound the
sound ones. Keyframes follow the target clip's length and speed. Speed changes the target's length (later clips make
room, as for any speed change; a clip that can't take the speed keeps its own). Actions `edit.pasteAttributes` / `edit.removeAttributes` take a text argument
(`"motion, effects"`, `"all"`); without one they ask the screens (`interfaceRequests`) to show the dialog.

### Groups (⌘G, ⇧⌘G)
```swift
model.canGroupSelection, model.selectionIsGrouped
model.groupSelection() -> Bool, model.ungroupSelection() -> Bool
model.groupedClips(of: id) -> [Clip]
model.moveSelection(by: delta, videoTracks: 0, audioTracks: 0, mode: .nearestFree) -> Bool
project.moveGrouped(id, toTrack:, start:, mode:)   // a dragged clip moves its whole group
project.trimGroupStart(id, to:), project.trimGroupEnd(id, to:)   // the group's outer edge trims all edge clips
project.move(clips:by:videoTracks:audioTracks:mode:)
```
Grouping several groups merges them; a group needs at least two clips that aren't linked to each other. The group
is stored on the clips (`Clip.groupID`), saved with the project and undone like any edit. Nesting clips takes them
out of their groups. Groups and links work together: a linked sound moves with its group. Plain edits on one clip
(the inspector, a split, a roll) still act on that clip alone.

### Suggested interface (ChatGPT's side)
- **Selecting:** tap selects (`select(id)`), Shift-tap or a "Select" mode adds (`select(id, extending: true)`), a
  marquee drag on empty timeline `select(ids)`. Draw every clip with `model.isSelected(id)` highlighted; grouped clips
  get a small group badge (`project.isGrouped`).
- **Dragging:** a clip drag uses `project.moveGrouped` (or `moveSelection(by:)` when several are selected) inside
  `beginDrag`/`endDrag`; dragging a group's outer edge uses `trimGroupStart`/`trimGroupEnd`. Option-drag makes
  copies: show the ghost while dragging and call `duplicateClips(ids, to:videoTracks:audioTracks:)` once at the drop.
- **⌘C, ⌘X, ⌘V, ⌘A:** `keyCommands(action:)` gives these the standard `copy(_:)`, `cut(_:)`, `paste(_:)` and
  `selectAll(_:)` selectors. The editor's responder implements them as `model.perform(actionID: "edit.copy")`,
  `"edit.cut"`, `Task { await model.paste() }` and `"edit.selectAll"`; `canPerformAction(_:withSender:)` returns
  `model.hasSelection` for copy and cut and `model.canPaste` for paste (no prompt). Its `pasteConfiguration` uses
  `EditorModel.pasteableTypeIdentifiers` (clips included). Leave them to the text field while one is typed in.
- **Context menu on clips:** Cut, Copy, Paste, Paste Insert, Paste Attributes…, Remove Attributes…, Duplicate,
  Group/Ungroup, Delete, Ripple Delete (each `perform(actionID:)`, greyed when `isEnabled` is false).
- **Paste Attributes dialog:** one checkbox per `ClipAttributes.named`, ticked from `model.clipboardAttributes`,
  greyed where `attributesApplicable` has none for the selection; OK runs `model.pasteAttributes(chosen)`. Remove
  Attributes is the same with `model.selectionAttributes` and `removeAttributes`.
- **Between windows (Stage Manager):** start a drag with `model.dragItemProvider()`; the other window's timeline
  drop goes through `importDropped` as for media.
- Show `model.message` after a paste that couldn't be done or brought in unlinked media.

## Export (Core: ExportSettings.swift; engine: Export/, Exporter.swift, EditorModel+Export.swift)
Settings are plain values in the core:
```swift
public struct ExportSettings {          // Codable, Hashable; init has defaults for every field
    var codec: ExportCodec              // .h264, .hevc, .hevcAlpha (not offered yet), .proRes422, .proRes422HQ; .title
    var resolution: ExportResolution    // .project, .uhd4K, .qhd1440, .fullHD1080, .hd720, .custom(width:height:); .title
    var frameRate: ExportFrameRate      // .project, .fps24, .fps25, .fps30, .fps50, .fps60; .title
    var bitrate: ExportBitrate          // .auto(ExportQuality: .low/.medium/.high/.best) or .custom(mbps:) (0.5…500)
    var keyframeInterval: Double        // seconds, 0 = encoder chooses; ignored for ProRes
    var audio: ExportAudio              // .none, .aac(AACBitrate: .kbps128/.kbps192/.kbps256/.kbps320), .pcm (.mov only); .title
    var range: ExportRange              // .whole, .range(TimeRange), .clip(UUID)
    var fileType: ExportFileType        // .mp4, .mov; ProRes, HEVC alpha and PCM always write .mov (`effectiveFileType`)
    var sizeTarget: ExportSizeTarget?   // at most this many bytes (below); nil: the bitrate as set
    func resolved(for: Project) throws -> ResolvedExport   // ExportSettingsError: .emptyRange, .tooLarge,
                                        // .hdrNeedsCodec, .targetSizeTooSmall(target:minimum:) (all readable)
    func estimatedFileSize(duration: Time, project: ProjectSettings) -> Int64
}
ResolvedExport: width, height, frameRate, videoBitsPerSecond, keyframeIntervalFrames, range, fileType,
    estimatedFileSize, estimatedFileSize(duration:)
ExportPreset.all: [ExportPreset]        // id, title, settings: "YouTube 4K60", "YouTube 1080p60",
    // "TikTok / Reels / Shorts 1080×1920", "Instagram square", "ProRes master", "Small file"
AudioExportSettings(format: AudioExportFormat, range: ExportRange)   // .m4a(AACBitrate) or .wav (24-bit 48 kHz)
```
Sizes: the named ones keep the project's shape and fit in their box turned the project's way (1080p of a vertical
project is 1080 × 1920; of a square one 1080 × 1080). Always even, 16…8192. A `.custom` size with both sides set
can change the shape: every clip is laid out again in the new frame by its fit mode. H.264 goes up to 4096 × 2304.
Auto bitrate = width × height × fps × bits per pixel (H.264 0.1, HEVC 0.06) × quality (0.5, 0.75, 1, 1.5).
The model has no in and out marks yet: `.range` is ready for them. The picture is SDR, or HDR with HEVC or ProRes (`ExportSettings.dynamicRange`, see "HDR").

Model (all on the main thread):
```swift
model.exportPresets: [ExportPreset]     // only those this device can make (ProRes needs a ProRes encoder)
model.exportCodecs: [ExportCodec]; model.canExport(_ codec) -> Bool
model.exportEstimate(_ settings) -> Int64?           // bytes; nil when it can't be exported (empty range…)
model.audioExportEstimate(_ settings: AudioExportSettings) -> Int64?
model.resolvedExport(_ settings) throws -> ResolvedExport   // to show the final size and bitrate
model.export(settings:) -> ExportJob    // starts at once
model.exportAudio(settings:) -> ExportJob
model.exportJob: ExportJob?             // the running or last job (e.g. to show it again after the sheet closed)
```
`ExportJob` (ObservableObject): `state` (`.preparing`, `.exporting`, `.finished`, `.failed(String)` with a sentence
to show, `.cancelled`; `state.isRunning`), `progress` 0…1, `secondsLeft: Double?` (nil until known),
`estimatedFileSize: Int64?`, `isPaused` (true while the app isn't in front: it waits and goes on when it is back;
the system keeps it alive for about half a minute), `outputURL`, `shareURL` (for `ShareLink` / a share sheet,
set when finished), `cancel()`, `saveToPhotos() async throws` (add-only permission; errors are `LocalizedError`
with readable text), `savedToPhotos`. Only one export runs at a time; a second one comes back `.failed`. The file
is in the temporary folder and the next export replaces it. Free space is checked before it starts.
The first export screen's `model.export(quality:)` and `exporter.progress` / `isExporting` / `cancel()` still work.
`model.export(settings:to:)` takes a destination URL (the queue uses it); without one the file goes to the temporary
Export folder as before.

### Target file size (Core: ExportSizeTarget.swift)
```swift
ExportSizeTarget(bytes:, lowerResolutionIfNeeded: true, headroom: 0.05, correction: 1)
ExportSizeTarget.megabytes(10)          // decimal MB (10 000 000 bytes), a little under limits counted in MiB
settings.sizeTarget = .megabytes(10)    // any export; ignored for ProRes (fixed data rate)
target.plan(codec:width:height:fps:audio:duration:normalVideoBitsPerSecond:) throws -> ExportSizePlan
    // width, height, videoBitsPerSecond, audio, loweredResolution, loweredAudio, estimatedBytes
target.minimumBytes(audio:duration:) -> Int64       // the smallest target that works for this length
target.corrected(actualBytes:) -> ExportSizeTarget? // the second pass's budget when the file came out too large
```
Video bitrate = (bytes × (1 − headroom) × correction × 8 / 1.01 container) / seconds − the sound's bitrate. When
the sound would take more than an eighth of a tight budget, AAC goes down to 128 kbit/s. Below 150 kbit/s for the
picture it throws `.targetSizeTooSmall` with the minimum. With `lowerResolutionIfNeeded` the size steps down, keeping
its shape (4K, 1440p, 1080p, 720p, 540p, 480p, 360p boxes), while the bits per pixel per frame are under 0.035
(H.264) / 0.021 (HEVC). The target is a ceiling: a short export keeps the settings' own bitrate. "Two pass": the
encoder can't hit a size exactly, so the queue measures the file and, when it is over, exports once more with the
budget scaled by target ÷ actual × 0.97 (`ExportQueue.needsSecondPass`). `estimatedFileSize` follows the plan.

### Presets for each site (Core: PlatformPresets.swift)
```swift
SocialPlatform: .tikTok, .youTubeShorts, .instagramReels, .youTube, .twitch, .discord, .x   // .title, .isVertical
PlatformPreset: id, platform, title, settings, maxDuration: Time?, minDuration: Time?, maxFileBytes: Int64?,
    shape (.vertical/.landscape/.any), note (one line about the site's limits), exportPreset
PlatformPreset.all / .presets(for: platform) / .preset(id)
preset.warnings(for: project, settings: nil) -> [PlatformWarning]   // .message, .isBlocking
model.platformPresets: [PlatformPreset]                // those this device can make
model.platformWarnings(preset, settings: nil) -> [PlatformWarning]
```
| Preset | Size | fps | Video | Sound | Limits warned about |
|---|---|---|---|---|---|
| TikTok | 1080×1920 | 60 | H.264 16 Mbit/s | AAC 256 | 3 s – 10 min, 4 GB |
| YouTube Shorts | 1080×1920 | 60 | H.264 16 | AAC 320 | 3 min |
| Instagram Reels | 1080×1920 | 30 | H.264 12 | AAC 256 | 3 s – 3 min, 4 GB |
| YouTube 1080p / 1080p60 | 1080p | 30 / 60 | H.264 10 / 15 | AAC 320 | 12 h |
| YouTube 4K / 4K60 | 4K | 30 / 60 | HEVC 45 / 68 | AAC 320 | 12 h |
| Twitch clip | 1080p | 60 | H.264 8 | AAC 192 | 60 s, 10 GB |
| Discord 10 / 50 / 500 MB | 720p / 1080p / 1080p | 30 / 60 / 60 | H.264 ≤ 12, from the length | AAC 192 (128 when tight) | the target size |
| X | 1080p | 60 | H.264 12 (≤ 512 MB) | AAC 192 | 0.5 s – 2:20, 512 MB |

The sizes named "1080p"/"4K" keep the project's shape; the tall ones are 1080 × 1920 whatever the project (clips
laid out again by their fit mode: warned as `.reframed`). Warnings: `.tooLong`, `.fileTooLarge`,
`.sizeTargetTooSmall`, `.emptyRange` are blocking (the site refuses it); `.tooShort`, `.notVertical`,
`.notLandscape`, `.reframed`, `.resolutionLowered` are advice. The sites change their limits now and then: the
numbers are in one place to update.

### Safe zones (Core: SafeZones.swift)
For the preview to draw over the picture, in fractions of the frame from its top-left corner (y down):
```swift
NormalizedRect(x:y:width:height:)       // intersection, union, contains, coveredFraction(by:), area
model.safeZones(for: platform?, settings: nil) -> SafeZones
    .covered: [CoveredArea]             // id ("top", "buttons", "bottom"), title (what is there), rect
    .titleSafe / .actionSafe            // 90% / 93% of the frame (5% / 3.5% in from each side)
    .clearArea: NormalizedRect?         // the space between the bands, a guide for where text goes
model.safeZoneWarnings(for: platform?, settings:) -> [SafeZoneWarning]   // .message, .item.clipID, .kind
Project.textItems(in:width:height:includeCaptions:) -> [SafeZoneItem]    // where each title and caption is drawn
SafeZones.check(_ items: [SafeZoneItem], tolerance: 0.02) -> [SafeZoneWarning]
```
Covered areas exist for TikTok, Shorts and Reels on a tall export only (approximate, from the sites' creator guides
and common templates; the apps move things now and then). For the others, and wide exports, only title-safe applies.
A title warns when more than 2% of it is under a covered area (`.covered(platform:areas:)`), else when it pokes out
of title-safe (`.outsideTitleSafe`). Where a title sits is estimated in the core as the title renderer lays it out
(centred, wrapped in 88% of the width, letters about 0.55 of their height wide, the clip's position, scale and turn;
keyframed values use their resting value), so treat it as a close guide.

### Export queue (Core: ExportQueue.swift; engine: Export/ExportQueueRunner.swift, Export/ExportBackgroundTime.swift,
EditorModel+ExportQueue.swift)
```swift
model.queueExport(settings:, title:, presetID: nil) throws -> ExportQueueItem   // range in settings: .whole,
    // .range(markedRange) for in to out, .clip(id); a snapshot of the project now: later edits don't change it
model.queueExport(preset: PlatformPreset, range: .whole) throws -> ExportQueueItem
model.queueExport(projectID:, settings:, title:) throws -> ExportQueueItem    // another project, as saved
model.exportQueue: ExportQueueRunner    // ObservableObject, the app's one queue
    .queue: ExportQueue                 // .items (in order), .running, .waiting, .isPaused, .overallProgress
    .job: ExportJob?                    // the running export: progress, secondsLeft, isPaused…
    .overallProgress                    // 0…1 over the exports queued together, weighted by length
    .cancel(id), .remove(id, deleteFile:), .removeDone(), .move(fromOffsets:toOffset:) (for onMove),
    .retry(id), .pause(), .resume(), .fileURL(for: item) -> URL?   // the finished file, for sharing
ExportQueueItem: id, projectName, title, presetID, settings, duration, status, progress (0…1), attempts, pass,
    added, ended
ExportQueueStatus: .waiting, .running, .finished(fileName:), .failed(String), .cancelled   // isPending, isDone
```
One export at a time, in list order. Each renders from its snapshot with a model of its own made only for exporting
(`EditorModel(project:store:exportOnly: true)`: never saves, no preview, leaves proxies and media alone), so the user
can go on editing meanwhile. Files go to Documents/Exports ("<project> - <preset>.mp4", numbered when taken), which
the Files app shows, and stay until the user deletes them. The queue is saved (Application Support/ExportQueue/
queue.json) after every change and read back at launch: an export that was running when the app ended starts again
from the beginning (a half-written file can't be continued; its file is removed); after 3 starts it is marked
failed. It notifies "Export finished / failed" when the app isn't in front (permission asked when the first export
is queued).

In the background: a UIKit background task covers about half a minute (the gap between exports included). On iOS 26
and later the queue also asks for a continued-processing task (`BGContinuedProcessingTask`, started from the user's
tap, strategy `.fail`): the system shows its progress and keeps the app running until the queue is done. Drawing
needs the graphics chip, which apps may only use in the background with that task's GPU access
(`BGTaskScheduler.supportedResources.contains(.gpu)`); until the owner turns on the "Background GPU Access"
capability for the app id and the `com.apple.developer.background-tasks.continued-processing.gpu` entitlement is added
to App/project.yml, exports pause in the background and go on when the app is back. If the system stops the task, or
suspends the app and the export fails after it, the export goes back to waiting and starts again. Info.plist:
`BGTaskSchedulerPermittedIdentifiers` = `com.destinovacall.editor.export.*` (App/project.yml). The continued-processing
code only builds with Xcode 26; should Apple's names differ, the `DISABLE_CONTINUED_PROCESSING` compilation condition
switches it off.

### Pro captions: cutting rules, languages, speakers, clean-up (Core: CaptionRules.swift, CaptionTracks.swift; engine: Captions.swift, CaptionTranslation.swift, EditorModel+Captions.swift)
```swift
// CaptionStyle gains (all decode from older saved styles with these defaults)
var mode: CaptionMode = .lines                  // .lines, .shortPhrases (3 words, 1 line), .singleWord; .title
var maxWordsPerCaption: Int = 0                 // 0: no limit (.shortPhrases then 3)
var closeGapsUnder: Time = 0.25 s               // a shorter gap between captions is closed (no flicker)
var keepNamesAndNumbersTogether: Bool = true    // never "New | York", "20 | kills", "$ | 5"; avoid ending on "the"
var cleanup: CaptionCleanup                     // captions only; the video is never cut here
var speakerStyles: [CaptionSpeakerStyle]        // speaker, color?, highlight?, verticalPosition?, horizontalPosition?
func withMode(_:) -> CaptionStyle               // short phrases / one word also set one line
func withSpeakerColors(count:) -> CaptionStyle  // CaptionSpeakerStyle.palette (white first)
func look(for speaker: Int?) -> (title, x, y)
CaptionCleanup(language: "", removeFillers: false, fillers: [String]? = nil, profanity: .off / .mask / .hide,
               extraProfanity: [], allowedWords: [])   // "word*" = starts with, "*word*" = inside
    .isProfane(_:), .masked(_:), defaultFillers (sounds only: um, uh, euh, äh…), defaultProfanity (en nl fr de es it pt)
TranscribedWord.speaker: Int?; TitleWord.speaker: Int?          // only written when set

// Core
Project.timedCaptionLines(words, style:, frameRate:)            // the one segmenter: burn-in, SRT, VTT, soft track
Project.cleanedCaptionWords(words, cleanup:) / profanityRanges(words, cleanup:)
Project.captionWords(_ timelineWords: [TimelineWord]) -> [TranscribedWord]   // with speakers
Project.wordsByLength(text, over: TimeRange, speaker:) -> [TranscribedWord]
project.captionTrackWords(trackID:) throws -> [(word, clipID)]
project.resegmentCaptions(trackID:style:keepLooks: true) throws
project.setCaptionSpeaker(_ clipID, speaker: Int?, style: CaptionStyle?) throws
project.addTranslatedCaptions(from: trackID, translations: [clipID: String], language: "fr", style:) throws -> UUID
project.bleepRanges(trackID:cleanup:) throws -> [TimeRange]     // frames, merged; masked words count
Project.subtitleCues(words:style:frameRate:speakerNames:)       // cues without a track, same rules
SubtitleOptions.speakerNames: [Int: String]; SubtitleCue.speaker: String?   // WebVTT `<v Name>`

// Engine (EditorModel)
static func captionLanguages() -> [RecognitionLanguage]          // id, name, onDevice; the user's own first
func generateCaptions(locale:style:onDeviceOnly: false) async -> Bool   // a close region is used if needed
func captionsFromTranscript(style:) -> Bool                      // "Add captions", keeps speakers
func resegmentCaptions(trackID:style:keepLooks:) -> Bool         // "Caption timing"
func setCaptionSpeaker(_ clipID, speaker:, style:) -> Bool       // "Caption speaker"
func assignTranscriptSpeaker(mediaID:words:speaker:) / assignTimelineSpeaker(_ run, speaker:)  // not undo steps
var captionSpeakerNames: [Int: String]; var targetCaptionTrack: UUID?
func captionBleepRanges(trackID:cleanup:) -> [TimeRange]; func addBleepMarkers(trackID:cleanup:) -> Int  // red "Bleep"
func subtitleText(format:track:keepStyling:range:speakerVoices: false) / exportSubtitles(…speakerVoices:)
static var canTranslateCaptions: Bool                            // iOS 18+
func captionTranslationLanguages() async -> [(language: Locale.Language, name: String)]
func captionTranslationStatus(from:to:) async -> CaptionTranslationStatus   // .ready, .needsDownload, .unsupported, .unavailable (+ message)
@available(iOS 18) func translateCaptions(trackID: UUID? = nil, to: Locale.Language, using: TranslationSession,
                                          style:) async -> UUID?   // "Translate captions": new track "Captions (fr)"
```
Cutting: a new caption after a pause of `gapToSplit`, a sentence's end, a speaker change, or a comma once a line is
full. When the next word doesn't fit (lines, words, `maxDuration`) the caption ends at the best place in it: a full
caption, punctuation and pauses score up, a break inside a number or a name scores far down, after "the" a little;
a short head (under half full) is only taken when the carried words still make a caption. Two lines are balanced
the same way. At most two lines. Timing as before (on frames, `minDuration`, never overlapping), plus gap closing.

Re-cutting (`resegmentCaptions`) reads the track's words back: a caption whose text still has as many words as its
timing keeps each word's time with the text as it is now (typed fixes, masks); an edited caption with more or fewer
words is spread over its clip by length. Line breaks typed by hand are not kept. With `keepLooks`, each new caption
keeps the look and place (whole transform) of the caption its first word came from. Turning the profanity filter
off doesn't unmask words already masked (the original words aren't in the captions any more).

Speakers: words from text-based editing's transcripts carry `speaker` (Apple's recogniser gives none: label runs
with `assignTimelineSpeaker`, or a caption with `setCaptionSpeaker`). A caption takes the speaker of most of its
words; `restyleCaptions` keeps speaker colours.

Translation: Apple hands out a `TranslationSession` only through SwiftUI. The screen sets
`TranslationSession.Configuration(source:target:)` and attaches
`.translationTask(config) { session in await model.translateCaptions(trackID: id, to: target, using: session) }`;
the system asks to download languages. Each caption is translated whole and keeps its time, look and place; its
words are spread by length (translated words have no heard timing); lines are re-wrapped, longer if needed rather
than losing words. On iOS 17 show `CaptionTranslationStatus.unavailable.message`.

Subtitles and soft tracks read the same title clips as the burned-in captions, so they always match;
`Project.subtitleCues(words:…)` gives the same cues straight from words. Actions: `text.captionsFromTranscript`,
`text.captionMode` (choice: lines, shortPhrases, singleWord; the selected or top captions track),
`text.bleepMarkers`.

**Not checked on a device yet**: `SFSpeechRecognizer.supportedLocales()` / `supportsOnDeviceRecognition` per
language (making a recogniser for each may take a moment), `LanguageAvailability.status(from:to:)` and
`supportedLanguages`, `TranslationSession.prepareTranslation()` and `translations(from:)` keeping each request's
`clientIdentifier`, and how the download prompt shows when the session comes from `.translationTask`.
App/Tests/CaptionEngineTests.swift checks the rest on the simulator.

## Stills, GIFs, subtitles and chapters (Core: StillExport.swift, SubtitleExport.swift, SoftSubtitles.swift, Chapters.swift; engine: Export/StillRenderer.swift, Export/ExportTextTracks.swift, EditorModel+ExportExtras.swift)
Every picture is drawn by the same compositor as export (all effects, titles, captions), at exactly the asked
frame (AVAssetImageGenerator with the video composition and zero tolerance).
```swift
// Stills
StillExportSettings(format: StillImageFormat, resolution: ExportResolution, quality: Double)
    // .png, .jpeg, .heic; .project = the project's full size; quality 0…1 for JPEG/HEIC
model.stillFormats: [StillImageFormat]                 // HEIC only where ImageIO writes it
model.exportStill(at: Time? = nil, settings:) async throws -> URL   // nil: the playhead, on the open timeline
FrameSequenceSettings(still:, interval: seconds, range: ExportRange, contactSheetColumns: Int?)
    .times(in: project) -> [Time]                      // start, then every interval, on frames; at most 1000
model.exportFrames(_ settings, progress: ((Double) -> Void)?) async throws -> [URL]  // the sheet last
model.saveImagesToPhotos(_ urls) async throws          // add-only permission, as photos

// Animated pictures
AnimatedExportSettings(format: .gif/.apng/.webP, width: 16…2048, fps: 1…50, loopCount: 0 = for ever,
                       colorQuality: .low/.medium/.high, dithering: Bool, range: ExportRange)
    .frames(in: project) -> [(time, delay)]            // delays on the format's steps (GIF 1/100 s), adding up
    .estimatedFileSize(project:) -> Int64              // rough
model.animatedFormats: [AnimatedImageFormat]           // WebP only where ImageIO can write it (see below)
model.animatedExportEstimate(_ settings) -> Int64?
model.exportAnimated(settings:) -> ExportJob           // kind .animated: progress, cancel, shareURL, saveToPhotos()

// Subtitles
SubtitleFormat: .srt, .webVTT, .plainText              // .title, .fileExtension
model.subtitleTracks: [Track]                          // tracks with titles, top first (captions tracks included)
model.subtitleText(format:, track: UUID? = nil, keepStyling: false, range: .whole) -> String
model.exportSubtitles(format:, track:, keepStyling:, range:) throws -> URL   // UTF-8 file named after the project
Project.captionTracks, subtitleCues(SubtitleOptions), subtitleText(format:options:), hidingCaptions()

// Chapters
model.youTubeChapters(range: .whole) -> (text: String, warnings: [ChapterWarning])   // warning.message
Project.chapters(range:) -> [Chapter]                  // from the markers, timed from the range's start

// New ExportSettings fields (older saved settings decode with these defaults)
includeCaptions: Bool = true      // false: captions tracks are hidden in the export only
embedSubtitles: Bool = false      // soft subtitle track (tx3g / mov_text), from subtitleTrackID (nil: top captions track)
subtitleTrackID: UUID? = nil
embedChapters: Bool = false       // the markers as a chapter track
model.canEmbedSubtitles(_ fileType) / canEmbedChapters(_ fileType) -> Bool
```
- **Captions tracks** are the video tracks `addCaptions` makes: named "Captions…" with title clips. Without a
  track id, subtitles come from the top one. Any track with titles can be chosen by id.
- **SRT**: numbered cues, `00:01:02,345 --> 00:01:04,000`, times rounded to the millisecond. Blank lines in a
  caption are removed (they would end the cue). Plain SRT keeps the text as typed; with styling, emphasised words
  are `<b>`, a colour other than white is `<font color>`, and `<`, `>`, `&` are written as entities.
- **WebVTT**: `WEBVTT`, cues with `.` before the milliseconds; `<`, `>`, `&` are always escaped. With styling: a
  STYLE block with a class per colour, `<b>` for emphasis, capitals when the title shows them, and the caption's
  place and alignment as `line:` and `align:` cue settings.
- **Transcript**: the words only; a new paragraph after a pause of 2 s or more.
- **Ranges**: cues are cut to the range and timed from its start (plus `SubtitleOptions.offset`), like the video.
- **YouTube chapters**: one line per marker, `MM:SS Name` (`H:MM:SS` from an hour). The first line is always
  00:00: an "Intro" is added when no marker is in the first second (warning `.addedStart`). Warnings for no
  markers, fewer than 3 chapters and chapters shorter than 10 s. Unnamed markers are "Chapter 1", "Chapter 2"….
- **Soft subtitles and chapter tracks**: 3GPP timed text samples (`TimedText`, tested in the core) over the whole
  range, empty samples in the gaps. The chapter track is a disabled text track linked to the video with a
  `chapterList` track association. Each is added only when `AVAssetWriter.canAdd` takes it on the device
  (`canEmbedSubtitles` asks once per file type); otherwise the video is written without it. Players show the
  subtitles as a plain white track (no styling); chapters show in QuickTime Player, Apple TV app and VLC.
  YouTube reads chapters from the description, not the file: use `youTubeChapters`.
- **Colour quality** (animated): low posterises to 4 levels per channel (64 colours), medium to 6 (216 colours,
  one GIF palette), high leaves it to the encoder. Dithering adds Core Image dither noise first. GIF is always
  cut to 256 colours per frame by ImageIO.
- **Not checked on a device yet**: animated WebP writing (ImageIO reads WebP on iOS 14+; writing isn't
  documented, so it is offered only when `CGImageDestinationCopyTypeIdentifiers` lists it), the tx3g sample
  description through `CMTextFormatDescriptionCreateFromBigEndianTextDescriptionData`, `.subtitle` and `.text`
  writer inputs in .mp4, and the chapter association. App/Tests/ExportExtrasTests.swift checks these on the Mac.

## Colour grading, LUTs and scopes (Core: ColorGrade.swift, CubeLUT.swift, BuiltInLooks.swift, ColorScopes.swift, ColorEdits.swift; engine: Color/, EditorModel+Color.swift)

`clip.color` (`ColorAdjustment`) keeps the basic correction and gains two parts (both decode from older files; a
clip with neither still plays as a plain frame):
```swift
public var lut: LUTReference?         // the creative look; nil for none
public var grade: ColorGrade          // .identity: nothing
public var isBasicOnly: Bool          // no look and no grade
```
Preview and export apply colour after the clip’s effects and before its masks. The grade operates in
Rec. 709 display space. The renderer uses `grade.active` so sections in `grade.off` keep their stored
values when bypassed. The six switches control tone, creative adjustments, curves, wheels, HSL secondary
and vignette. Bypassing creative adjustments leaves the separate LUT in place.

1. Basic exposure, contrast, saturation, temperature and tint
2. Tone adjustments for highlights, shadows, whites and blacks
3. Colour match
4. LUT mixed by intensity at the clip’s source time
5. Creative vibrance, faded film and split tints
6. Luma, red, green, blue and hue vs saturation curves
7. Gain, lift and gamma wheels
8. HSL secondary
9. Creative sharpening or softening
10. Vignette

`ColorAdjustment.applyGrade(_:lut:intensity:)` supplies the reference for steps 2–8. The renderer
applies detail and vignette to the picture because they depend on neighbouring pixels or position.
The Metal kernels live in `Color/ColorKernels.metal`.

### Animated colour
```swift
public enum ColorParameter: String, CaseIterable {   // .title, .range, value(in:), set(_:in:)
    case exposure, contrast, saturation, temperature, tint, highlights, shadows, whites, blacks
    case vibrance, fadedFilm, sharpen, vignetteAmount, vignetteMidpoint, vignetteRoundness, vignetteFeather
}
ColorAdjustment.keyframes: [ColorParameter: [Keyframe]]   // source time; written only when there are some
ColorAdjustment.value(of:at:) -> Double; ColorAdjustment.at(_ sourceTime:) -> ColorAdjustment   // what to draw
Project.setColorValue(_:_:of:at:)          // keyframe-aware: with keyframes, sets the one at the timeline time
Project.setColorKeyframing(_:_:of:at:); Project.setColorKeyframeEasing(_:_:of:at:); Project.removeColorKeyframe(_:of:at:)
KeyframedProperty.color(ColorParameter)    // every keyframe graph edit
```
Renderers draw `clip.color.at(clip.sourceTime(at: t))`, never `clip.color` directly.

### Looks (LUTs)
```swift
public struct LUTReference {           // Codable, Hashable
    var id: String                     // "builtin.<BuiltInLook>" or an imported file's UUID string
    var name: String                   // to show
    var intensity: Double              // 0…1
    var intensityKeyframes: [Keyframe] // source time; empty = not animated
    func intensity(at sourceTime: Time) -> Double
    static func builtIn(_: BuiltInLook, intensity: Double = 1) -> LUTReference
    var builtInLook: BuiltInLook?; var importedID: UUID?
}
public enum BuiltInLook: CaseIterable { case tealOrange, warmFilm, coolNight, bleachBypass, vividGaming, blackAndWhite; var title: String }
public struct CubeLUT { static func parse(_ text: String) throws -> CubeLUT; func cubeText() -> String; func apply(_:) }   // CubeLUTError: "Line 12: …"
```
Model (each one undo step on the selected clip):
```swift
model.builtInLooks: [LUTReference]                    // "Teal & orange", "Warm film", "Cool night", "Bleach bypass", "Vivid gaming", "Black & white"
model.importedLUTs: [LUTLibrary.Imported]             // this project's .cube files: id, name, size, is3D, .reference
model.importLUT(url:) async throws -> LUTReference    // from the Files picker (UTType "com.adobe.cube" or by extension .cube); error text is readable
model.deleteImportedLUT(_ id: UUID) -> Bool           // false + model.message while a clip uses it
model.setLUT(_ lut: LUTReference?, intensity: Double? = nil) -> Bool   // nil removes
model.setLUTIntensity(_ value: Double) -> Bool         // keyframe-aware, at the playhead; wrap a slider in beginDrag/endDrag("Look intensity")
model.setLUTIntensityKeyframing(_ on: Bool) -> Bool; model.removeLUTIntensityKeyframe()
model.setLUTIntensityKeyframeEasing(_ easing: Easing) -> Bool   // the keyframe at the playhead; keeps its value
```
Imported files are copied to `<project folder>/LUTs/<id>.cube` (names in `LUTs/index.json`), so a duplicated project
keeps them and a clip refers to a look only by id. A look whose file is missing draws nothing.
Drawing: each look's cube (64³ at most, about 4 MB) and each colour match's are made once and kept (`LUTLibrary`
by look id, 64 MB in all; `CubeCache` by the match's value), each with one CIColorCube filter set up with it
(`ColorCube`), used under a lock from every compositor thread, so no frame rebuilds or hands over the table.

### Grade
```swift
public struct ColorGrade {
    var match: ColorMatch?             // "Match to"; strength 0…1
    var curves: ColorCurves            // luma, red, green, blue: ToneCurve; hueVsSaturation, hueVsHue, hueVsLuma: HueCurve;
                                       // lumaVsSaturation, saturationVsSaturation: LevelCurve
    var lift, gamma, gain: ColorWheel  // red, green, blue, luma, each −1…1
    var secondaries: [HSLSecondary]    // applied in order, each keyed on what the ones before gave; at most 8
    var secondary: HSLSecondary?       // the first (setting nil removes them all), for code that knows only one
}
ToneCurve(points: [CurvePoint(x, y)])  // 0…1 both; up to 16 points; monotone cubic; empty or the two corners = none
HueCurve(points:)                      // x = hue in turns (0 red, 1/3 green, 2/3 blue; wraps), y 0…2 (1 = no change):
                                       // hueVsSaturation ×y; hueVsHue turns the hue (y − 1)·180°;
                                       // hueVsLuma adds (y − 1)·0.5 × the colour's saturation
LevelCurve(points:)                    // x = luma (lumaVsSaturation) or HSV saturation (saturationVsSaturation), 0…1,
                                       // y = saturation ×0…2; flat beyond the ends
ColorWheel(hue: degrees, strength: 0…1, luma: −1…1)   // a puck position; wheel.puck reads it back
HSLSecondary: hue, hueRange, hueSoftness (degrees); saturationLow/High/Softness, lumaLow/High/Softness (0…1);
              invert; hueShift (−180…180), saturation (0…2), brightness (−1…1), contrast, temperature, tint (−1…1);
              showMask with maskPreview (.colorOnGray, .colorOnBlack, .whiteOnBlack); blur 0…1 (the key's edges,
              blurred by the renderer: 1 ≈ 2 % of the frame's height)
secondary.picked(from: [SIMD3<Double>]) -> HSLSecondary?   // the eyedropper: ranges around sampled colours
```
Files: one secondary is written as `secondary` (as before); more than one as `secondaries`, with the first also as
`secondary` so older apps show it. Reading, `secondaries` wins.

Export (Core: ColorExport.swift): `color.exportedLUT(size: 33, lut: table, at: sourceTime, title:) -> CubeLUT`, then
`.cubeText()` to save. It is `colorFunction`: `applyBasic` (the basic correction in linear light: ×2^exposure,
Core Image's colour controls, the white balance `whiteBalance(temperature:tint:)`), then `applyGrade`, each entry
kept in 0…1. Sharpen, the vignette and a blurred key work on the picture and aren't in it.
The references the renderers follow: `ColorCurves.apply` (RGB curves, then saturation ×hueVsSat×lumaVsSat×satVsSat,
then hue vs hue, then hue vs luma, all read from the colour after the RGB curves) and `HSLSecondary.apply` / `mask`
(the change: hue shift, saturation, brightness, contrast around 0.5, then temperature and tint).
Wheels per channel: x·(1 + gain), then + lift·(1 − x), then x^(2^−gamma). Model: `model.adjustGrade(_ name: = "Grade",
_ change: (inout ColorGrade) -> Void) -> Bool` (wrap drags in beginDrag/endDrag), `model.resetGrade()`. The look's
intensity and the numbers in "Animated colour" can be keyframed; curves, wheels and the secondary can't.

### Auto and Match to
```swift
model.autoColor() async -> Bool        // selected clip, at the playhead (else its middle): sets exposure and the gain/lift balance
model.matchColor(to clipID: UUID, strength: Double = 1) async -> Bool   // Lab mean and spread of that clip's frame (as shown)
model.removeColorMatch(); model.setColorMatchStrength(_:)
```
Auto measures the clip's own picture before its colour: exposure from the median (highlights never pushed past
white), white balance from the brightest 2 % (gain), black balance from the darkest 2 % (lift). Core:
`ColorAnalysis.auto(_:)`, `ColorAnalysis.match(source:reference:)`, `Project.applyAutoColor`, `setColorMatch`.

Auto Tone in Basic Correction uses the ungraded clip frame and applies six values together.
```swift
model.autoTone() async -> Bool           // selected clip, measured before colour correction
FrameColorStats.measure(_ colors: [SIMD3<Double>]) -> FrameColorStats   // 256-bin luma histogram; average shadows/midtones/highlights
AutoTone.suggest(_ stats: FrameColorStats, midtone: Double = 0.42) -> AutoTone   // exposure, contrast, whites, blacks, temperature, tint
Project.applyAutoTone(_ tone: AutoTone, to clipID: UUID, at time: Time?)   // keyframe-aware, one undo step
```
Exposure brings the median to 0.42 (never pushing the brightest 0.5 % past 0.98, ±2 stops); whites and blacks put
the brightest and darkest 0.5 % at 0.95 and 0.03; contrast moves the middle 80 % of tones towards a spread of 0.6;
temperature and tint make the midtones and highlights grey on average, unless the frame is strongly coloured.

### Scopes
```swift
model.showScopes(_ kinds: Set<ScopeKind>)   // .waveform, .parade, .vectorscope, .histogram; [] when the panel closes
model.scopes: ScopeImages?                  // @Published; at most 10 a second while playing
struct ScopeImages { waveform, parade, vectorscope, histogram: CGImage?; vectorscopeSide: Int; analysis: ScopeAnalysis; kinds; made }
ScopeAnalysis.vectorTarget(SIMD3(r, g, b), side:) -> (x, y)   // where a colour's target box goes on the vectorscope
```
The pictures are light traces on a clear background (draw the panel's background and scale lines under them):
waveform and parade are 256 columns × 128 levels (top 100 %), parade three of them side by side; vectorscope 128 ×
128 with blue to the right and red up; histogram 256 × 100. The compositor hands each drawn preview frame to the
scope tap; the tap shrinks it on the graphics chip to 256 wide and measures it on a background queue, skipping frames
while busy, so playback never waits. Paused, opening the panel draws the frame on screen once more for it.

### Suggested layout (like Lumetri; ChatGPT's side)
A "Colour" inspector with collapsible sections, in the order of drawing:
- **Basic**: Auto button, exposure, contrast, saturation, temperature, tint (the existing sliders), reset.
- **Creative**: look picker (thumbnails of the built-in looks, the project's imported ones, "Import .cube…", "None"),
  intensity slider with a keyframe button.
- **Curves**: a square curve editor with tabs Luma / Red / Green / Blue (tap to add a point, drag, drag off to
  remove), and a Hue vs Saturation strip below it.
- **Colour wheels**: three wheels (Shadows = lift, Midtones = gamma, Highlights = gain), each with a brightness slider
  beside it; double tap resets.
- **HSL secondary**: an eyedropper (`picked(from:)`) or hue picker, range sliders for hue, saturation and luma with
  softness, blur, a "Show mask" switch with its three previews, then hue shift, saturation, brightness, contrast,
  temperature and tint.
- **Match**: "Match to…" (pick a clip), strength, remove.
- **Scopes**: a panel over or beside the preview with a picker for the four kinds (call `showScopes` when it opens
  or changes and `showScopes([])` when it closes).

## HDR (Core: HDR.swift, ExportSettings.swift; engine: Color/HDRRenderer.swift, Color/HDRKernels.metal, Compositor.swift, EditorModel+HDR.swift)
iPhones record HDR (HLG, as Dolby Vision 8.4). A project is SDR (Rec. 709) or HDR (BT.2020, HLG or PQ). It starts
SDR; when the first video on its timeline is HDR the engine suggests HDR (as the first video sets the frame rate).
In an SDR project (or an SDR export) HDR clips are brought down to SDR; in an HDR project SDR clips, titles and
graphics sit at reference white (203 nits, BT.2408) and HDR highlights go above it.
```swift
// Core
enum TransferFunction { case sdr, hlg, pq }
struct MediaColorInfo { transfer, primaries (.rec709/.p3/.rec2020), dolbyVision: Bool, bitDepth: Int?; isHDR; title }
MediaItem.color: MediaColorInfo?    // read at import (videos); for older projects read on open, no undo step
                                    // (fillMediaDetails); nil until then (taken as SDR); MediaItem.isHDR
enum ProjectDynamicRange { case sdr, hlg, pq; title; isHDR }
ProjectSettings.dynamicRange (default .sdr), .dynamicRangeChosen   // written to the file only when set
Project.suggestedDynamicRange: ProjectDynamicRange?   // HDR to offer; nil once picked, or when the first video is SDR
Project.setDynamicRange(_:)                            // also marks it picked
enum HDRToneMapping { case automatic, natural, highlights, clip; title; curve(_:); map(_:) }
Clip.toneMapping: HDRToneMapping?   // nil = .automatic; Project.setToneMapping(_:for:) (refused on locked tracks)
enum ColorPipeline { case sdr, sdrToneMapped, hdr(TransferFunction) }; Project.colorPipeline(output:)
enum ExportDynamicRange { case project, sdr, hlg, pq }; ExportSettings.dynamicRange (default .project)
ExportCodec.supportsHDR   // HEVC and ProRes; H.264 is always SDR
ResolvedExport.dynamicRange; ExportSettingsError.hdrNeedsCodec(codec)
HDRMath   // PQ / HLG reference maths the kernels follow (1.0 = 203 nits, HLG on a 1000-nit display)

// EditorModel
model.dynamicRange                       // the project's
model.suggestedDynamicRange              // non-nil: show the suggestion
model.setDynamicRange(.hlg)              // one undo step; the preview redraws in it
model.declineHDRSuggestion()             // keeps SDR, stops suggesting
model.mediaColor(mediaID)                // MediaColorInfo? for a badge ("HDR", "Dolby Vision")
model.selectedClipIsHDR                  // show the tone mapping choice
model.selectedToneMapping / model.setToneMapping(.natural) / setToneMapping(_:for:)
model.screenShowsHDR                     // the device's screen shows HDR (EDR headroom > 1)
```
How it is drawn:
- **SDR project, HDR clips on Automatic** (`ColorPipeline.sdr`): exactly as before, 8-bit Rec. 709; the system
  (AVFoundation) brings HDR clips down. Fast.
- **SDR project, an HDR clip on Natural / Keep highlights / Clip highlights** (`.sdrToneMapped`): HDR clips come to
  the compositor as recorded and each is brought down by its method (`HDRToneMapping.curve`, on the brightest
  component so hues stay); Automatic clips use Natural then. Natural keeps everything under 75% of white as it is
  and rolls off above (reference white lands at about 91%); Keep highlights rolls off from 50%; Clip highlights cuts
  at white.
- **HDR project** (`.hdr(.hlg / .pq)`): Core Image works in linear BT.2020, 16-bit floating point; frames are
  64RGBAHalf holding HLG or PQ values, tagged BT.2020. HLG and PQ are decoded and encoded by the app's kernels.
  Looks, LUTs, curves, wheels and HSL (made for SDR) grade the picture up to reference white; what is above white is
  added back unchanged (`HDRMath.gradeKeepingHighlights`), so SDR clips grade as in an SDR project and highlights
  keep their light. Effects see values above 1 in HDR highlights. Render-cache units are HEVC Main10 tagged as the
  project.
- **Export**: `.project` writes what the project is; HDR is HEVC Main10 (or ProRes) tagged BT.2020 with HLG or PQ,
  with about a quarter more bits on an automatic bitrate. `.project` with H.264 writes SDR (presets keep working);
  `.hlg`/`.pq` with H.264 is refused (`hdrNeedsCodec`). `.sdr` writes an SDR file of an HDR project, tone mapped as
  in an SDR project.
- **Preview**: the player shows an HDR project's frames as HDR on screens that show HDR (iPad Pro, recent iPhones),
  through the same preview surface; elsewhere the system shows them as it shows any HDR video.

Suggested interface (ChatGPT's side):
- Project settings: "Colour" picker with SDR / HDR (HLG) / HDR (PQ), a line under it: "HDR looks best on HDR
  screens and needs HEVC or ProRes to export."
- When `model.suggestedDynamicRange` is non-nil after adding media: a small banner "This video is HDR. Make the
  project HDR?" with "Make HDR" (`setDynamicRange(suggested)`) and "Keep SDR" (`declineHDRSuggestion()`).
- An "HDR" badge on HDR media in the media browser and on the clip in the inspector (`mediaColor(_:)?.title`).
- Inspector, for an HDR clip (`selectedClipIsHDR`) in an SDR project: "HDR to SDR" picker with
  `HDRToneMapping.allCases` (`title`).
- Export sheet: "Dynamic range" picker (`ExportDynamicRange.allCases`); when HDR is picked and the codec is H.264,
  switch to HEVC or show `ExportSettingsError.hdrNeedsCodec`'s message.

## Adjustment layers, nesting and multicam (Core: Adjustment.swift, Nesting.swift, NestedRender.swift, Multicam.swift; engine: EditorModel+Nesting.swift, Compositor+Nesting.swift, CompositionBuilder.swift)

Every `EditorModel` call below is one undo step.

### Adjustment layers
- Media kind `MediaKind.adjustment` (no file, no length, like a title). Core: `Project.insertAdjustmentLayer(at:duration:track:mode:)`,
  `Project.isAdjustmentLayer(_ clip)`, `MediaItem.hasFile` / `hasNoLength`. Render plan: `RenderSegment.Layer.isAdjustment`.
- Model: `model.addAdjustmentLayer()` (at the playhead, 5 s, on the highest unlocked video track above V1, selected),
  `model.isAdjustmentLayer(clipID)`.
- Its effects, colour (look, grade), masks, transform, opacity, fades and blend mode apply to everything drawn under
  it during its range (the lower tracks; inside a compound clip, only that clip's content). It is moved, trimmed,
  split, copied and faded like any clip, and uses the same inspectors as a video clip (no speed, no sound).
- Suggested UI: an "Adjustment layer" tool next to "Add title"; on the timeline a plain bar (no thumbnails) in its own
  colour with its name; Effect Controls and Colour as for a video clip.

### Nested sequences (compound clips)
- Model: `Project.nested: [NestedSequence]` (`id`, `name`, `tracks`, `multicam`), saved with the project (older files
  have none). A compound clip is a clip of a `MediaKind.sequence` media item whose id is the nested sequence's id; its
  length is the sequence's (`refreshNestedMedia()` keeps it at least as long as every use). It is moved, trimmed, cut,
  sped up and linked like a video; one with sound has a linked sound clip on an audio track, like a video.
- Core: `nest(clipIDs:name:) -> UUID` (the compound clip; linked clips come along, timing kept),
  `unnest(_ clipID) -> [UUID]` (the content it shows goes back, with new ids; the sequence stays in the media list;
  throws `NestError.notSimple` for a compound at another speed or with a ramp/reverse/freeze),
  `nestedSequence(_:)`, `sequenceTracks(_:)`, `isCompoundClip(_:)`, `sequence(_:contains:)`,
  `focused(on:) -> Project?` / `absorb(_:)` (edit inside), `expandedTracks(of:on:among:)`, `flattenedForPlayback()`.
  Errors: `NestError` (`nothingToNest`, `notACompoundClip`, `wouldContainItself`, `notSimple`, `noSuchSequence`).
- A sequence never holds itself: placing it (or one that holds it) inside it throws `NestError.wouldContainItself`;
  `problems()` also checks every nested sequence's own tracks ("in <name>: …"), cycles, and media items.
- Model: `model.nestSelection(_ clipIDs: [UUID] = [], name:)` (default: the selected clip and its linked clips;
  selects the compound clip), `model.unnest()` (the selected compound clip), `model.isCompoundClip(clipID)`.
- Editing inside: `model.openSequence(id)` (a nested sequence's id, or a compound clip's on the open timeline),
  `model.closeSequence()`, `model.timelinePath` (open sequences, outermost first; empty on the main timeline),
  `model.timelineNames` (["Main", …] for a path bar). While one is open, `model.project` is that sequence (its
  `tracks`), the player plays it, and every existing call edits it unchanged. `model.rootProject` is the whole
  project (saved, exported). Markers and in/out marks are the project's, shared by every timeline.
- Rendering: the compound clip's content is drawn on its own (its tracks' layers in `RenderSegment.Layer.nested`),
  then the compound clip's effects, colour, masks, transform, opacity and blend apply to it as a whole. Its speed
  applies to its content (a ramp counts as its average speed; reverse and freeze frames are not applied inside).
  Its volume multiplies its content's (volume keyframes and audio effects on the compound clip don't reach it).
- Suggested UI: "Nest" in the clip menu (and for a multi-selection, passing its ids), "Unnest" on a compound clip;
  a compound clip drawn as a clip with a stacked-layers badge and its name; double-tap opens it
  (`openSequence(clip.id)`); a path bar over the timeline from `timelineNames`, tapping a part closes back to it
  (`closeSequence()` until there). Nested sequences show in the media list like other media (`place(mediaID)`).

### Multicam
- Core: `createMulticam(media:sync:name:) -> UUID` (a nested sequence with `multicam: MulticamInfo`: each video on a
  track "Angle n" with its sound linked on an audio track; a sound file is an angle with sound only),
  `MulticamSync` (`.start`, `.timecode([Time])`, `.syncPoints([Time])` (a clap or marker in each file),
  `.audio([Waveform])`, `.offsets([Time])` from `AudioSync`), `MulticamSyncMath.starts(timecodes:)`, `starts(syncPoints:)`, `starts(audio:maxLag:)`,
  `offset(of:against:maxLag:)` (loudness cross-correlation, coarse then 1/100 s), `switchAngle(_:to:at:) -> UUID`,
  `setMulticamAudio(_:angle:followsVideo:)`. `Clip.multicamAngle` (nil: the first angle); `MulticamInfo.angles`
  (`name`, `videoTrackID`, `audioTrackID`), `audioAngle`, `audioFollowsVideo`.
- A multicam sequence is placed like any (`model.place(sequenceID)`). Switching an angle cuts the clip at that time
  and the part after shows the new angle, so cuts are ordinary cuts (roll, trim and undo work).
- Model: `model.createMulticam(_ mediaIDs, sync:name:) -> UUID?`, `await model.createMulticamSyncedBySound(_:name:)`,
  `model.multicamClipAtPlayhead`, `model.multicamAngles(of: clipID) -> [String]`, `model.switchAngle(_ angle, at:)`
  (default at the playhead: tap while playing, as in Premiere), `model.setMulticamAudio(of:angle:followsVideo:)`.
- Suggested UI: "Create multicam" in the media list's multi-select (sync choice: sound / timecode / start);
  a multicam view with one tile per angle above the timeline (tiles from thumbnails of each angle's media), tapping a
  tile (or keys 1–9 on iPad keyboards) calls `switchAngle(i)` while playing; angle names on the clip pieces.
## Proxies and media management (Core: Proxies.swift; engine: Proxies/, MediaResolver.swift, EditorModel+Media.swift)
Proxies are small copies of heavy videos that only the preview plays; export always reads the original files.
The setting is per device (UserDefaults "proxyMode"), not saved in the project.
```swift
// Core
enum ProxyMode: String, CaseIterable, Identifiable { case off, auto, always; var title: String; var usesProxies: Bool }
enum ProxyStatus: Hashable { case none, queued, making(progress: Double), ready, failed; var isReady: Bool; var isBusy: Bool }
struct VideoTraits { width, height, framesPerSecond, codec: VideoCodecFamily (.h264/.hevc/.prores/.other), bitsPerComponent, bitsPerSecond }
ProxyPolicy.isHeavy(_:) / wantsProxy(_:mode:) / proxySize(width:height:longSide:) / longSide (1280), smallLongSide (960)
ProxyCacheKey.fileName(mediaID:fileName:byteCount:longSide:) / partialName(_:) / belongs(_:to:) / mediaID(of:)
FrameTiming.analyze([Time]) -> FrameTimingReport? { isVariable, suggestedRate, typicalFrame, irregularShare }
FrameTiming.constantRateMap(sourceTimes:start:duration:rate:) -> [Int]
Project.mediaUsage: [UUID: [MediaUse]]   // MediaUse { trackID, clipID, range }; unused items: []
Project.unusedMedia: [MediaItem]; Project.removeUnusedMedia() -> [MediaItem]   // drops their sourceMarks too
struct StorageUse { media, proxies, caches, other: Int64; var total: Int64 }

// EditorModel
model.proxyMode: ProxyMode                       // get/set; default .auto
model.proxyStatus(for: mediaID) -> ProxyStatus
model.makeProxies(for: [UUID])                   // videos only, whatever the mode
model.deleteProxies()
model.mediaUsage: [UUID: [MediaUse]]
model.removeUnusedMedia() -> Int                 // one undo step "Remove unused media"; returns how many went
model.storageUsed: StorageUse                    // reads the disk: ask when a screen shows it
model.clearCaches()                              // this project's proxies and waveforms
model.needsOptimizing(mediaID) -> Bool           // uneven frame times (phone/screen recording)
model.optimizeMedia(mediaID) async -> Bool       // one undo step "Optimise media"
model.mediaManager                               // ObservableObject: observe for progress
model.mediaManager.proxyStatuses: [UUID: ProxyStatus]; .optimizing: [UUID: Double]; .variableFrameRate: [UUID: FrameRate]
```
- Compare with `ProxyStatus.none` written out (or `switch`): a bare `.none` next to an optional means
  `Optional.none`.
- Which media get one: `.auto` makes proxies for heavy videos (`ProxyPolicy.isHeavy`: above 1080p, 1080p above
  60 fps, ProRes, 10-bit/HDR, HEVC above 60 Mbit/s or anything above 100 Mbit/s); `.always` also for every video
  larger than a proxy; `.off` makes none by itself and plays none (`makeProxies` still makes them for later).
- A proxy is H.264, long side 1280 (same shape, even sides), a key frame every half second, no frame reordering,
  Rec. 709, every frame at its original time (same frame rate, variable or not, same start), ending where the
  original's picture ends. It holds no sound: the preview plays the original's sound track with it, so the sound
  is the very same.
- HDR files (HLG or PQ, `VideoTraits.transfer` / `isHDR`) get an HDR proxy instead: HEVC Main10, tagged with the
  file's own transfer function, primaries and matrix, holding the same HLG / PQ values only scaled (no colour
  conversion), so in an HDR project (or with tone mapping) a proxied HDR clip looks as the original does. Named
  apart (`ProxyCacheKey.fileName(hdr: true)`, `…-v1-hdr-1280.mov`): 8-bit proxies made of HDR files before are
  made anew and removed once the new one is done. Where HEVC can't be written the HDR proxy fails and the preview
  plays the original.
- One proxy is made at a time, in the background; progress per item in `proxyStatuses`. Removing a media item
  from the project (or changing its file) cancels its proxy.
- Cache: `Library/Caches/Proxies/` for the whole app, never in the project's folder, so `ProjectStore.duplicate`
  copies none (the copy keeps its media ids and finds the same proxies) and they aren't backed up. Names come from
  `ProxyCacheKey` (media id + fingerprint of the file's name and size + version + size). A proxy is written as
  `….partial.mov` and renamed when done; a partial one found when the project opens is made again.
- The hook: `CompositionBuilder.build(_:library:filler:media:)` takes a `MediaResolver` (media id → the opened
  file to read). The player's builds pass `model.previewMedia`; export, captions and thumbnails pass nothing and so
  read the originals. A proxy's `MediaLibrary.Loaded` has the original's length, turn (`preferredTransform`) and
  sound; placement uses the media item's own size (`FrameLayer.original`, fit modes work on fractions of the
  picture), so nothing moves when the preview switches between proxy and original.
- Removed media files (`removeUnusedMedia`, the file an optimised copy replaced) stay until the model is released
  or the project is next opened, so undo still works; then the ones the project no longer uses are deleted
  (`removed-media.json` in the project folder remembers them across restarts).
- Optimised media: the frame times of each video are sampled in the background (up to 900 frames, nothing
  decoded); `needsOptimizing` is true when more than 5% of the steps are over a quarter frame off. The copy is
  HEVC at full size (Main 10 for 10-bit files, the source's colour tags), constant rate
  (`FrameTimingReport.suggestedRate`, repeating or skipping frames by `FrameTiming.constantRateMap`), the same
  length, the sound copied unchanged; it becomes the item's file (and `frameRate`).
## Stabilisation, tracking and auto reframe (Core: Stabilize.swift, Tracking.swift, Reframe.swift; engine: Analysis/, EditorModel+Tracking.swift)

Each analysis reads the clip's frames in the background with Apple's Vision, one at a time per project. Observe
`model.analysis` (`AnalysisProgress`: `kind: AnalysisKind?` (`.stabilize`, `.track`, `.faces`, `.reframe`, with
`title`), `fraction` 0…1, `clipID`, `isRunning`) for a progress bar, and `model.cancelAnalysis()` to stop: nothing
changes then. Every model call below is `@MainActor async -> Bool` (discardable) unless shown otherwise; the result
goes on as ONE undo step; false means nothing changed (`model.message` says why; no message when cancelled).
Everything is in the clip's media time, so split, trim and speed keep working.

### Stabilisation (video clips only)
```swift
public enum StabilizationMode: String, Codable, CaseIterable, Sendable { case smooth, noMotion; public var title: String }
public struct Stabilization: Hashable, Codable, Sendable {   // Clip.stabilization: Stabilization? (nil = off)
    public var analysisID: UUID          // the <id>.motion file in the project's Analysis folder
    public var clipID: UUID              // the clip it was made for (split halves share it)
    public var sourceRange: TimeRange    // media time the analysis covers (the clip ±1 s)
    public var mode: StabilizationMode   // .smooth (default) or .noMotion (tripod)
    public var smoothness: Double        // 0…100, default 50 (Stabilization.smoothnessRange)
    public var autoScale: Bool           // default true: crop follows the analysis
    public var crop: Double              // zoom 1…4 that hides the edges (Stabilization.cropRange)
    public var maxZoom: Double           // 1…3, default 1.5: auto-scale's limit; past it the correction eases off
}
model.stabilize(_ clipID: UUID, smoothness: Double = 50, mode: StabilizationMode = .smooth) async -> Bool   // "Stabilise"
model.adjustStabilization(_ clipID: UUID, _ change: (inout Stabilization) -> Void)   // sync, "Stabilisation"; no new analysis
model.removeStabilization(_ clipID: UUID)                                             // sync, "Remove stabilisation"
model.stabilizationInfo(_ clipID: UUID) -> EditorModel.StabilizationInfo?
//   .stabilization, .neededZoom, .edgesShow, .needsAnalysis (trimmed past the analysis), .isAnalysed (file found)
// Core: Project.setStabilization(_:of:), Project.stabilizationNeedsAnalysis(_:); `adjust` never changes it.
```
Drawn before everything else of the clip (effects, colour, masks, its transform), so masks and tracking see the
steadied picture. **Stabilise first, then track**: re-stabilising a tracked clip needs tracking again.

### Tracking and blurring
```swift
public struct PictureBox { centerX, centerY, width, height }   // like a mask: picture widths/heights from the centre, y down
public enum MaskMode: String, Codable, CaseIterable, Sendable { case cut, blur, pixelate; public var title: String }
// Mask gains (decodeIfPresent): mode: MaskMode (.cut), amount: Double (Mask.amountRange 1…200, default 40, px at 1080)
// .blur / .pixelate masks cut nothing: they blur or pixelate the picture inside them (outside when inverted);
// their feather, opacity and keyframes work as for any mask. Mask.cutting(_:) lists the ones that cut.
model.trackMask(clipID: UUID, maskID: UUID, from time: Time? = nil, backwards: Bool = true, followSize: Bool = true)  // "Track mask"
model.attach(clipID: UUID, toTrackOf targetID: UUID, maskID: UUID? = nil, region: PictureBox? = nil, from time: Time? = nil)  // "Attach to track"
model.blurFaces(clipID: UUID, mode: MaskMode = .blur, amount: Double = Mask.defaultAmount)   // "Blur faces"
```
- `trackMask` follows what the mask covers from the playhead (or `time`) to the clip's end and back to its start;
  keyframes on the mask's position and size, fewest that stay within about a pixel.
- `attach`: the follower (a title, sticker or video on a track above) gets x/y keyframes in its own media time
  wherever both clips play, keeping the offset it has at the playhead. With a mask that was tracked, its keyframes
  are reused (no new tracking); otherwise the mask or `region` is tracked now.
- `blurFaces`: one blurred ellipse mask per face, shown only while that face is there.

### Auto reframe
```swift
model.autoReframe(clipID: UUID, smoothness: Double = 50, zoom: Double? = nil) async -> Bool
// Project.autoReframe(_:subject:smoothness:zoom:), Project.centringPosition(of:pictureX:pictureY:)
```
Choose the project shape first. Auto reframe fills the frame and replaces the position keys and
motion path. With Auto zoom off, it follows the largest face or a point of interest, preserving scale
animation. Auto zoom uses measured face heights and replaces scale keys in the same undo step.
The target is 20–90% of frame height (`zoom` 0.2–0.9), capped at 4× scale. When no face size can be
measured, the editor leaves the clip unchanged. Both modes retain rotation.

### Suggested interface
- Inspector of a video clip, section "Stabilise": a Stabilise button (shows `model.analysis` progress with Cancel
  while `analysis.clipID == clip.id`), then a Smoothness slider (0…100, `beginDrag`/`adjustStabilization`/`endDrag`),
  a Smooth motion / No motion picker, an Auto-scale switch with the zoom shown ("Zoom 112%") and a Crop slider when
  it is off, a note "Some edges show" when `edgesShow`, "Analyse again" when `needsAnalysis` or `!isAnalysed`, and
  Remove.
- Masks section: per mask a Mode picker (Mask / Blur / Pixelate) with an Amount slider for Blur and Pixelate, and a
  "Track" button (forwards and backwards from the playhead) with a progress bar and Cancel.
- A "Blur faces" one-tap button in the clip's toolbar or Effects browser.
- On a title or overlay clip: "Follow…", then pick a tracked mask of a clip under it (or draw a box on the
  preview), calling `attach`.
- In Motion, select Auto reframe on an unlocked video clip. Set Smoothness and optionally Auto zoom
  before running the analysis. The command palette uses position-only mode.

## Loudness, noise reduction and mixer (Core: LoudnessMeter.swift, TruePeakLimiter.swift, SpectralDenoise.swift, DeEssHum.swift, Mixer.swift; engine: Audio/, Export/ExportAudioFinish.swift, EditorModel+Audio.swift)

Plain-Swift DSP in the core (shared with other ports); the app feeds it the mixed sound and uses Accelerate's FFT.
```swift
// Core – loudness (EBU R128 / ITU-R BS.1770-4)
final class LoudnessMeter(sampleRate:channels:keepsHistory: = true, truePeak: = true)
    process(interleaved:frames:), process(planar:frames:), process(_ [Float]), reset()
    momentary (400 ms), shortTerm (3 s), integrated (gated: −70 LUFS, then −10 LU), loudnessRange (EBU Tech 3342),
    truePeak (dBTP, 4× oversampled), samplePeak, maxMomentary, maxShortTerm, report: LoudnessReport
struct LoudnessReport { integrated: Double? (LUFS), loudnessRange (LU), truePeak: Double? (dBTP), samplePeak,
                        maxMomentary, maxShortTerm, seconds; func gain(to: LoudnessTarget) -> Double? (dB); .silent }
enum LoudnessTarget { .streaming (−14), .podcast (−16), .broadcast (−23), .custom(Double) (−40…−5);
                      lufs, title, presets, truePeakCeiling (−1 dBTP) }
KWeighting.shelf(sampleRate:), .highPass(sampleRate:), .channelWeights(_:);  lufs(meanSquare:), meanSquare(lufs:)
TruePeakDetector, BiquadSection (.notch, .highPass, .bandPass, .highShelf, magnitude), BiquadMemory
final class TruePeakLimiter(sampleRate:channels:ceiling: = −1, lookahead: 5 ms, release: 0.1 s)
    latency (frames), process(interleaved:frames:gain:), flush(into:), processWhole(_:gain:), deepestGain
// Core – noise reduction, de-esser, hum
protocol SpectralTransform (size, forward, inverse); RadixTwoFFT(size:); SpectralFrames.size(sampleRate:)/hop/window
struct NoiseProfile { sampleRate, frameSize, power: [Float];
    static learn(from: [Float], sampleRate:, range: Range<Int>? = nil, quietest: 0.1, transform:) -> NoiseProfile?
    power(frameSize:sampleRate:), isSound }
final class SpectralDenoiser(sampleRate:channels:transform:) { amount, latency, setProfile(_:), process, reset }
final class DeEsser(sampleRate:channels:) { set(frequency:threshold:range:), process, reset, lastReduction }
final class DeHummer(sampleRate:channels:) { set(frequency:harmonics:amount:), process, reset }
AudioEffect.noiseProfile: NoiseProfile?                // on .denoise; nil: the noise is followed as it plays
mutating func setNoiseProfile(_: NoiseProfile?, of effectID: UUID, in clipID: UUID) throws
func soundClip(for clipID: UUID) -> Clip?               // the clip that plays a clip's sound (itself or linked)
// Core – mixer
Track.volume (0…4, 1), Track.pan (−1…1, 0), Track.solo;  Project.masterVolume (0…4, 1)
Project.hasSolo, isAudible(_ track), mixGain(of: track)   // fader × master, 0 when muted or soloed out
mutating setTrackVolume(_:to:), setTrackPan(_:to:), setTrackMuted(_:_:), setTrackSolo(_:_:exclusive: = false),
         setMasterVolume(_:), changeClipGain(_ clipID, by dB) throws -> Double   // dB really applied
Mixer.panGains(_:) -> (left, right), Mixer.decibels(_:), Mixer.gain(decibels:), Mixer.volumeRange, panRange
ExportSettings.loudnessTarget: LoudnessTarget?, AudioExportSettings.loudnessTarget   // nil: as mixed

// Engine (EditorModel)
enum LoudnessScope { case clip(UUID), track(UUID), mix }
@MainActor func measureLoudness(scope:) async -> LoudnessReport          // .silent when silent or cancelled
@MainActor @discardableResult func normalizeLoudness(target:scope:) async -> Bool   // "Normalise loudness"
@MainActor @discardableResult func learnNoiseProfile(clipID:range: TimeRange?) async -> Bool   // "Learn noise"
model.loudnessProgress: LoudnessProgress   // fraction, isMeasuring, lastReport, cancel()
setTrackVolume(_:_:), setTrackPan(_:_:), setTrackMuted(_:_:), setTrackSolo(_:_:exclusive:), setMasterVolume(_:)
model.audioMeters: AudioMeters             // levels: AudioLevels (channels [L, R]: ChannelLevel peak, rms dBFS,
                                           // clipped; momentary LUFS?), peakHold, resetPeakHold()
```
- **Loudness**: K-weighting (coefficients worked out for any sample rate, equal to BS.1770's at 48 kHz), 100 ms
  blocks, 400 ms gating blocks every 100 ms. A 1 kHz sine at −23 dBFS in both stereo channels reads −23.0 LUFS
  (EBU Tech 3341 case 1); a −20 dBFS sine reads −20 LUFS in stereo and −23 LUFS in one channel only. The engine
  measures by reading the mixed sound like export does (`LoudnessAnalyzer`, 48 kHz stereo) on a background thread.
  `.clip` measures the clip's own sound (its volume and effects, not its track's fader or pan); `.track` the
  track alone with its fader and pan; `.mix` everything.
- **Normalise**: `.clip` and `.track` change each clip's volume (and volume keyframes) by the gain it needs, up
  to +12 dB at its loudest point (`message` says when a clip couldn't get there); `.mix` changes the master fader.
  Peaks aren't limited while playing.
- **Export with a loudness target**: the export first measures the mix over its range (the job stays in
  `.preparing` meanwhile), then puts the sound through that gain and `TruePeakLimiter` at −1 dBTP between the
  reader and the writer. The limiter's delay is taken out, so the sound stays in sync.
- **Noise reduction**: frames of about 21 ms (1024 samples at 48 kHz), a quarter hop, square-root Hann windows; a
  Wiener gain with the decision-directed estimate, smoothed over neighbouring frequencies, never below
  −30 dB × amount. With a learned profile that is the noise; without, the noise floor is followed from the quiet
  moments as it plays (it may rise about 3 dB a second). The effect delays its clip's sound by one frame (about
  21 ms): an effects tap can't read ahead. `learnNoiseProfile` with a `range` (timeline, inside the clip) takes
  that stretch as noise only; without, the quietest tenth of the clip (at most its first two minutes).
- **De-esser**: a high shelf at `frequency` comes down by three quarters of how far the high band is over the
  threshold, at most `range` dB. **Hum removal**: narrow notches (about 5 Hz wide) at the frequency and its
  harmonics.
- **Mixer**: a track's fader and the master multiply its clips' volume curves; pan is an equal-power balance
  (centred: unchanged). When any track is soloed only soloed tracks are heard; a muted track is never heard.
  Mixer changes are allowed on locked tracks. A compound clip's content plays through the fader, pan and solo of
  the track the compound clip is on (times its own tracks' faders inside). Gains over 1 are given by the lane's tap (the audio mix's volume
  stops at 1).
- **Meters**: about 20 times a second while sound plays. AVFoundation has no tap on the finished mix, so each
  lane's tap reports its own level and they are added: peaks add (worst case), RMS and loudness add as power.
  Exact with one track playing.

Suggested interface (ChatGPT's side): a Mixer panel with a strip per track (fader in dB, pan knob, M and S
buttons) and a master strip with the meters and momentary LUFS; a "Loudness" sheet with Measure (clip, track or
mix, a progress bar, then integrated / range / true peak), a target picker (`LoudnessTarget.presets` + custom) and
Normalise; a loudness picker in the export sheet; in the noise reduction effect, "Learn noise" (marked range or
automatic).
## Track effects, submixes and sends (Core: MixRouting.swift, Mixer.swift; engine: Audio/AudioLaneProgram.swift, Audio/AudioEffectsTap.swift, Audio/AudioMeters.swift, CompositionBuilder.swift, EditorModel+Mixer.swift)

Premiere Pro's audio track mixer past the faders. The sound's way:
```
clip volume and fades → clip effects → TRACK effects → track fader → track pan ─┬→ output: a submix … or the master
                                                                                └→ sends (level, pre or post fader) → a submix …
submix: its effects → its fader → its pan → its output (another submix or the master)
master: its effects → the master fader → (export: loudness target gain → true-peak limiter)
```
```swift
// Core
public enum MixStrip: Hashable, Codable, Sendable { case track(UUID), submix(UUID), master }
public struct Submix: Identifiable { id, name, effects: [AudioEffect], volume (0…4, 1), pan (−1…1, 0), muted, solo,
                                     output: UUID?  /* nil: master */ }
public struct AudioSend: Identifiable { id, submix: UUID, level (0…4, 1), preFader (false) }
public struct TrackMix { trackID, effects: [AudioEffect], output: UUID?, sends: [AudioSend], isDefault }
public struct MixRouting { submixes, tracks: [TrackMix], masterEffects, isEmpty, track(_:), submix(_:) }
Project.mix: MixRouting                      // saved as "mix" only when something is set
Project.trackMix(_ trackID) -> TrackMix, submix(_:) -> Submix?, mixEffects(_ strip) -> [AudioEffect],
        submixChain(from: UUID?) -> [Submix], mixPaths(for: Track) -> [MixPath]
Project.hasSolo (tracks or submixes), isAudible(_ track) (through its output), mixGain(of:) (product of the faders
        on its output's way, 0 when not heard)
// Edits (one History step each, allowed on locked tracks; refused edits change nothing)
@discardableResult addSubmix(name: String? = nil) -> Submix          // "Submix 1", "Submix 2"…
removeSubmix(_:)            // what went into it goes where it went; sends to it are removed
renameSubmix(_:to:), moveSubmix(_:to:), setSubmixVolume(_:to:), setSubmixPan(_:to:), setSubmixMuted(_:_:),
setSubmixSolo(_:_:exclusive:), setSubmixOutput(_:to: UUID?)          // a loop: EditError.outOfRange
setTrackOutput(_ trackID, to: UUID?)
@discardableResult addSend(from: trackID, to: submixID, level: = 1, preFader: = false) -> AudioSend
removeSend(_:from:), setSendLevel(_:of:to:), setSendPreFader(_:of:_:)
@discardableResult addMixEffect(_ kind: AudioEffectKind, to: MixStrip) -> AudioEffect
removeMixEffect(_:from:), moveMixEffect(_:in:to:), setMixEffectEnabled(_:in:_:)          // false: bypass
setMixEffectParameter(_ key, of:, in:, to:, at: Time?), setMixEffectKeyframing(_:parameter:of:in:at:),
setMixEffectKeyframeEasing(_:parameter:of:in:at:), removeMixEffectKeyframe(parameter:of:in:at:),
hasMixKeyframe(parameter:of:in:at:) -> Bool, setMixNoiseProfile(_:of:in:)
// What the engine plays (and other ports can use): every way a track reaches the master
public struct MixStage { role: .strip(MixStrip) | .send(UUID), effects (switched-on), gain, pan, metered }
public struct MixPath { send: UUID?, stages, gain, hasEffects, foldingGains(), render(_:effect:meter:) }
public final class PeakLimiter(sampleRate:) { set(ceiling:releaseMs:inputGain:), process, reset, gain }

// Engine (EditorModel, one undo step each; wrap sliders in beginDrag/endDrag)
addSubmix(name:) -> Submix?, removeSubmix, renameSubmix, moveSubmix, setSubmixVolume, setSubmixPan,
setSubmixMuted, setSubmixSolo(_:_:exclusive:), setSubmixOutput(_:to:), setTrackOutput(_:to:),
addSend(from:to:level:preFader:) -> AudioSend?, removeSend, setSendLevel, setSendPreFader,
addMixEffect(_:to:) -> AudioEffect?, removeMixEffect, moveMixEffect, setMixEffectEnabled,
setMixEffectParameter(_:of:in:to:at: = playhead), setMixEffectKeyframing, setMixEffectKeyframeEasing,
removeMixEffectKeyframe
model.audioMeters.level(of: MixStrip) -> AudioLevels   // peak and RMS per side; .master also has momentary LUFS
model.audioMeters.strips: [MixStrip: AudioLevels]      // published about 20 times a second while playing
```
- **Effects**: any `AudioEffectKind` on a track, a submix or the master, in order, with bypass
  (`enabled`). Settings and keyframes work as on clips, but keyframe times are **timeline times** (they stay put
  when clips move, like Premiere's track keyframes). Settings change once per audio block (about 10–20 ms).
- **Order**: clip effects, then the track's effects, then its fader and pan (track effects are pre-fader, as
  Premiere's inserts). Since this change a clip's effects also work before the track's fader and the master
  (before, a fader turned down fed a clip's compressor less); it only shows with dynamics effects on clips.
- **Mute and solo**: a muted submix silences everything going into it (sends from other tracks to other submixes
  still play). When anything is soloed, a track is heard where it, or a submix on the way, is soloed. A muted
  track is never heard, sends included. Exclusive solo clears tracks' and submixes' solos.
- **Sends**: post-fader by default (after the track's fader and pan, so the fader moves them too); pre-fader takes
  the sound after the track's effects only. For a reverb bus, put a reverb with mix 1 on the submix.
- **Compound clips**: their content plays through the effects, output and sends of the track the compound clip
  is on and shows on that track's meter. Routing set on a nested sequence's own tracks isn't used when it plays
  inside another timeline.
- **Removed tracks**: their routing entry stays in the file (ignored) so undo brings it back.
- **Saved files**: nothing is written until something is set, so older files and the Windows app's files read and
  write back exactly as before. The Windows app (Rust core) doesn't know "mix" yet: it would drop it on save.

**How the engine plays it, and the trade-off.** AVFoundation mixes the composition's audio tracks itself and
offers no tap on a bus or on the finished mix: only one MTAudioProcessingTap per composition track (the existing
effects taps). So a submix or the master can't be a real summing point while AVPlayer plays. Instead each track's
lanes run their whole path in their own tap (`AudioLaneProgram.stages`): the track's effects, fader and pan, then
each submix's effects, fader and pan on the way, then the master's effects and fader. A send is another copy of
the track's lanes (the same clips placed again on new composition tracks, so the file is read twice) running the
send's path. Playback, export and loudness measuring all use the same taps, so **what you hear is what exports**.
What this means for the owner:
- Exact: everything linear, as if the sound were really summed first: faders, pans, sends, EQ, high and low pass,
  echo and reverb (a reverb on a bus sounds the same; each track just runs its own copy of it).
- Per track instead of on the sum: dynamics and level-dependent effects on a submix or the master (compressor,
  limiter, noise gate, de-esser, voice enhance, noise reduction). A compressor on a "Dialogue" bus compresses each
  dialogue track on its own; a master limiter keeps each track under the ceiling, not their sum. For a hard
  ceiling on the finished file, use the export's loudness target: its true-peak limiter works on the real mix.
- Cost: each effect on a submix or the master runs once per track lane going into it (two lanes per track, plus
  two per send). Fine for a few tracks and buses; heavy reverbs on the master of a 20-track project cost CPU.
- No added delay: every effect here runs in the tap with no look-ahead (the limiter has none; noise reduction
  delays by its usual 21 ms, as on clips).
- When nothing on a path has effects (and no clip on the track has effects), its gains go into the clips' volume
  curves as before and the lane may need no tap at all (export, loudness). While playing, the meters need the
  gains in the tap.
- Not verified on a device: whether AVFoundation keeps calling a lane's tap in gaps between clips and after a
  track's last clip, which decides whether reverb and echo tails on a track or bus ring out there (with clip
  effects it was already so).

**Meters**: each track and submix strip is metered after its fader and pan (`AudioMeters.strips`, peak and RMS
per side, no loudness); a track is metered on its own output only, a submix on every lane going into it, added as
the master is (peaks add, RMS adds as power). The master (`levels`) is unchanged.

**Loudness**: `measureLoudness(.track)` now includes the track's effects but not its submixes, sends or the master's
effects; `.clip` leaves all mixer effects out; `.mix` and an export's loudness target measure the mix with
everything, so normalising (which moves the master fader, after the master's effects) stays exact.

Suggested interface (ChatGPT's side), like Premiere's Audio Track Mixer:
- A strip per track, then one per submix, then the master, each with: an effects rack at the top (five slots,
  "+" opens the effect list, a long press: bypass, remove, move; tapping one opens its settings with the keyframe
  buttons used for clip effects, at the playhead), a sends area (submix picker, level knob, pre/post toggle), the
  output picker ("Master" or a submix; loops are refused, show them greyed out), pan knob, M and S buttons,
  fader in dB and a meter (`level(of:)`).
- "Add submix" at the end of the strips; rename by tapping its name; a submix strip in a different tint.
## Beats, sync by sound and silence removal (Core: BeatDetection.swift, AudioSync.swift, SilenceRemoval.swift; engine: Audio/AnalysisAudioReader.swift, EditorModel+AudioAnalysis.swift)

Plain-Swift DSP in the core, tested on Linux with made-up click tracks, shifted noise and silences. The engine reads a
file's sound for analysis with `AVAssetReader` at 11 025 Hz, the channels averaged into one (`AnalysisAudioCache`,
off the main thread, cancellable, kept in memory while the project is open). Silence uses the waveforms that are
already made for the timeline. Every change is one undo step through `History`.

```swift
// Core – the sound read for analysis
struct AnalysisSignal { sampleRate; samples: [Float]; duration; static standardRate = 11_025; static downmix(_:channels:sampleRate:) }

// Core – beats (saved on the media item, in the file's own time; older files have none)
MediaItem.beats: BeatGrid?
struct BeatGrid: Codable { bpm; beats: [Time]; beatsPerBar; firstDownbeat; confidence (0…1)
                           isDownbeat(_ index) -> Bool; downbeats: [Time]; cleaned(length:) }
struct BeatSettings { minBPM 60, maxBPM 200, preferredBPM 120, beatsPerBar 4, tightness 100; clamped }
BeatDetector.analyze(_ signal, settings:) -> BeatGrid?     // nil: too short or silent
BeatDetector.onsetEnvelope(_:) -> OnsetEnvelope; tempo(_:settings:); track(_:period:tightness:); downbeatPhase(…)
struct TimelineBeat { time; isDownbeat; clipID; index }
Project.setBeatGrid(_ grid: BeatGrid?, for mediaID) throws              // noSuchMedia
Project.timelineBeats(clipIDs: Set<UUID>? = nil, excluding: Set<UUID> = []) -> [TimelineBeat]
Project.beatSnapPoints(ignoring: UUID?) -> [Time]
Project.snapPoints(ignoring:extra:beats: Bool) -> [Time]                // the old snapPoints plus the beats
Project.addBeatMarkers(clipID:every: = 1, downbeatsOnly: = false, color: = .purple) throws -> Int
Project.cutToBeats(_ clipIDs, every: = 1, beatSource: UUID? = nil) throws -> [UUID]   // outOfRange: no beats
Project.splitAtBeats(_ clipIDs, every: = 1, beatSource: UUID? = nil) throws -> [UUID] // the new pieces

// Core – sync by sound
struct AudioSyncResult { offset: Time /* the other file's start in the reference file's time */; confidence (0…1);
                         correlation; static trustworthy = 0.3 }
AudioSync.offset(of: other, against: reference, maxLag: Time? = nil) -> AudioSyncResult?
AudioSync.offsets(_ signals, maxLag:) -> [AudioSyncResult?]               // against the first
Project.syncedStart(of: clipID, to: referenceID, offset:) throws -> Time
Project.syncClips(to referenceID, offsets: [UUID: Time]) throws -> [UUID]   // noRoom, outOfRange
MulticamSync.offsets([Time])                                                // createMulticam from AudioSync's offsets

// Core – silence
struct SilenceSettings { threshold −40 dB, minLength 0.5 s, padding 0.1 s, ignoreSoundsShorterThan 0.05 s,
                         step 10 ms; clamped; static thresholdRange −70…−10 }
SilenceDetector.silences(levels:start:step:settings:frameRate:) -> [TimeRange]
Project.timelineLevels(waveforms:tracks:step:) -> [Double]                  // dB, the loudest track heard
Project.findSilences(waveforms:settings:tracks:within:) -> [TimeRange]      // on frames
Project.removeSilences(_ ranges, tracks:) throws -> [TimeRange]             // = extract(ranges:tracks:)

// Engine (EditorModel)
let audioAnalysis: AudioAnalysisProgress    // observe: job (.beats/.sync/.silence, `title`), fraction, isRunning,
                                            // lastSync [clip id: AudioSyncResult]; cancel()
lazy var analysisAudio: AnalysisAudioCache  // signal(for:cancel:progress:) async, forget(_:)
@Published var snapToBeats: Bool
func snapPoints(ignoring: UUID?, extra: [Time] = []) -> [Time]   // use instead of project.snapPoints in drags
func beatSnapPoints(ignoring: UUID? = nil) -> [Time]             // empty while snapToBeats is off
func beatGrid(of mediaID) -> BeatGrid?;  var timelineBeats: [TimelineBeat];  var beatSourceClip: Clip?
@MainActor func detectBeats(mediaID:settings:) async -> BeatGrid?           // "Detect beats"
@MainActor func detectBeats(clipID: UUID? = nil, settings:) async -> Bool   // the selected clip's media
func clearBeats(mediaID:) -> Bool                                            // "Clear beats"
func addBeatMarkers(clipID: UUID? = nil, every: = 1, downbeatsOnly: = false) -> Bool   // "Add beat markers"
func defaultBeatTargets() -> [UUID]       // the selected clip and the ones after it on its track
func cutToBeats(_ clipIDs: [UUID] = [], every: Int = 1) -> Bool              // "Cut to the beat"
func splitAtBeats(_ clipIDs: [UUID] = [], every: Int = 1) -> Bool            // "Split at beats"
func defaultSyncReference(for clipID) -> Clip?
@MainActor func findSync(reference:clips:maxLag:) async -> [UUID: AudioSyncResult]   // nothing changes
@MainActor func syncBySound(reference: UUID? = nil, clips: [UUID] = [], minimumConfidence: = 0.3, maxLag:) async -> Bool  // "Sync by sound"
@MainActor func createMulticamSyncedBySound(_:name:) async -> UUID?          // now by the sound itself
@MainActor func silencePreview(settings:tracks:within:) async -> [TimeRange] // within: the marks when set
func removeSilences(_ ranges: [TimeRange], tracks: [UUID]? = nil) -> Bool    // "Remove silences"
@MainActor func removeSilences(settings:tracks:) async -> Bool               // preview and apply in one go
func cancelAudioAnalysis()
```

- **Beats**: spectral flux (frames of ~46 ms every 10 ms, log magnitudes, rises summed; the slow drift taken out),
  the tempo from its autocorrelation weighted by a log-normal around `preferredBPM` (so 128 BPM isn't taken for 64),
  the beats by dynamic programming (Ellis 2007), each moved onto the strongest onset within 10 ms; the downbeats are
  the beat of the bar with the strongest low (< 150 Hz) onsets. A click track comes out within a beat per minute and
  20 ms of each click. Beats in silence at the ends are dropped. `confidence` under ~0.1: no steady beat (the
  model refuses under 0.05 and says so). Beats follow every edit: they are mapped through each clip's timing
  (speed, ramps, reverse; none in a freeze frame); a linked picture and sound give each beat once.
- **Cut to the beat**: each clip (one per link group, in time order) is trimmed at its end, rippling, to `every`
  beats after the first beat at or after its start; clips that touched then all start and end on beats. A clip
  whose media runs out ends on the last beat it reaches. The beats come from every clip with beats except those
  being cut (or `beatSource`), worked out again after each trim. **Split at beats** cuts on every `every`th beat
  inside each clip, linked clips along.
- **Sync by sound**: the loudness every 10 ms in dB, minus its one-second average, cross-correlated over every lag with
  FFTs and scored per lag by Pearson correlation times √overlap (Fisher z), so a lucky short overlap doesn't win;
  then the samples themselves ±15 ms around it, between samples, ignoring the sign (a microphone wired backwards
  still lines up). Recordings 7.3456 s apart, one quieter, hissy and inverted, come out within half a millisecond.
  `confidence` = the correlation × how far the best lag's significance stands above the next best lag's (≥ 0.25 s
  away): unrelated sounds and steady beats (which match at every beat) score low. The clip moves with its linked
  clips on its own track; a head that would start before 0 is trimmed off; `noRoom` when something is in the way
  (nothing changes). Clips at different speeds, ramped, reversed or frozen can't be synced (`outOfRange`).
- **Silence**: the level is the loudest track heard (waveform peaks × clip volume, every 10 ms). 8-bit peaks mean
  −42 dBFS is the quietest level told apart from digital silence. Stretches below the threshold at least `minLength`
  long (sounds shorter than `ignoreSoundsShorterThan` inside them ignored) lose `padding` on each side (not at the
  timeline's start and end) and are rounded inwards to frames. Removing is `extract(ranges:)`: every unlocked track
  (or `tracks`) and the tracks linked to what is cut, so picture and sound stay together, and the playhead stays on
  the same moment. Gaps and stretches where nothing with sound plays count as silence.

Actions (category Audio): `audio.detectBeats` (clip), `audio.snapToBeats` (flag; switches), `audio.beatMarkers`,
`audio.cutToBeats`, `audio.splitAtBeats` (beats: 1…64, 1), `audio.syncBySound` (clip: the reference),
`audio.removeSilences` (threshold dB, −40). No default shortcuts.

### Suggested interface (ChatGPT's side)
- **Beats**: "Detect beats" in a music clip's menu and the audio inspector (`audioAnalysis` bar with Cancel);
  then the BPM and confidence there, beats drawn as ticks along the clip from `timelineBeats` (downbeats taller,
  in the marker purple), a magnet-with-note toggle next to the snapping toggle (`snapToBeats`). In the timeline's
  drag code, take the points from `model.snapPoints(ignoring:extra:)` (it adds the beats when on).
- **Cut to the beat** sheet (from the clip menu with several clips, or the selected clip): "Every 1 / 2 / 4 / 8
  beats" segmented control, a "Split instead of trim" switch, then Apply (`cutToBeats` / `splitAtBeats`). "Add beat
  markers" with "Bars only".
- **Sync by sound**: "Sync by sound" in the clip menu when another clip with sound plays beside it (enabled per
  `canPerform`); a sheet listing the clips with each one's confidence from `findSync` (green ≥ 0.6, amber 0.3…0.6,
  red below, which isn't applied unless the user lowers `minimumConfidence`), then Apply. In "Create multicam",
  the sound choice uses `createMulticamSyncedBySound` and shows `lastSync`.
- **Remove silences** sheet: threshold slider (`SilenceSettings.thresholdRange`, dB), minimum length (0.2…3 s),
  padding (0…0.5 s), which tracks count (dialogue only is common), "Between marks only"; a live preview from
  `silencePreview` drawn as red bands on the timeline and a list with ticks and times ("12 silences, 1:23 in all"),
  then "Remove n" (`removeSilences(_:)` with the ticked ones).

## Remix: music to length (Core: MusicRemix.swift, BeatDetection.swift; engine: EditorModel+Remix.swift)

As Premiere's Remix: a music clip made a chosen length by cutting the song and joining it again where it sounds the
same, so it starts at its own start and ends at its own ending, only where the video ends. A target longer than the
song extends it by playing sections again (the same search; jumps then go backwards). Plain Swift in the core,
tested on Linux with made-up songs (sections of different chords and loudness over a click track, repeated
choruses).

```swift
// Core – planning
enum MusicRemixCrossfade: String, Codable { none, short /* ~50 ms, at least a frame */, beat /* one beat */ }
struct MusicRemixSettings: Codable { toleranceBeats 1; jumpCost 1; keepIntroBars 2; keepOutroBars 2;
                                     trimSilence true; crossfade .short }
struct MusicRemixSegment: Codable { sourceStart; sourceEnd; duration }        // media time
struct MusicRemixJump: Codable { from; to; similarity (0…1); onDownbeat; keepsBar }
struct MusicRemixPlan: Codable { mediaID?; segments; jumps; target; duration; beat; withinTolerance;
                                 songRange; error /* duration − target */; extends }
enum MusicRemixError: Error { noBeat, tooShort, tooLong, cancelled, notMusic, linkedToPicture, noRoom, noTarget }
struct MusicBeatFeatures { beats; phase; beatsPerBar; chroma [[12]]; timbre [[8]]; loudness (dB); songStart; songEnd }
MusicRemixer.songRange(_ signal, trim: = true) -> TimeRange            // silence at the ends left out
MusicRemixer.features(_ signal, grid:, trimSilence: = true) -> MusicBeatFeatures
MusicRemixer.plan(_ signal, grid: BeatGrid?, target: Time, settings:, progress:, isCancelled:) throws -> MusicRemixPlan
MusicRemixer.plan(features:target:settings:progress:isCancelled:) throws -> MusicRemixPlan

// Core – on the timeline
enum MusicRemixTarget { duration(Time), endingAt(Time) /* playhead */, videoEnd, marks }
struct MusicRemixSource { mediaID; trackIndex; clipIDs; start; end; isRemix }
Project.musicRemixSource(of clipID) throws -> MusicRemixSource     // notMusic, linkedToPicture
Project.musicRemixRange(of clipID, target:) throws -> TimeRange     // start and length, on frames; noTarget
Project.applyMusicRemix(_ plan, to clipID, at start: Time? = nil, crossfade: = .short) throws -> [UUID]
                                                                    // noRoom, trackLocked; the pieces in order

// Engine (EditorModel)
enum MusicRemixEnd: String, CaseIterable { videoEnd, playhead, marks; title }
var remixClip: Clip?                                   // the selected clip when it can be remixed
func remixTarget(_ end: MusicRemixEnd) -> MusicRemixTarget
func remixRange(clipID: UUID? = nil, to: MusicRemixEnd) -> TimeRange?      // for showing before it runs
@MainActor func remixMusic(clipID: UUID? = nil, to: MusicRemixTarget, settings:) async -> MusicRemixPlan?  // "Remix music"
@MainActor func remixMusic(clipID: UUID? = nil, to: MusicRemixEnd, settings:) async -> MusicRemixPlan?
// progress and cancel: audioAnalysis (job .remix, "Remixing the music"), cancel()
```

- **Profile per beat**: an FFT of the analysis sound (2048 points, hop 1024 at 11 025 Hz), each frame's magnitudes
  summed into the 12 pitch classes (65 Hz…2.1 kHz, the chroma) and 8 log-spaced bands (50 Hz…5 kHz, the timbre),
  averaged over the frames inside each beat; the loudness from the samples. Two beats' similarity = 0.55 × chroma
  cosine + 0.3 × timbre cosine + 0.15 × (1 − loudness difference / 12 dB). A jump from beat boundary p to q is
  judged by the bar before and the bar after each (the self-similarity matrix's diagonal around (p, q)).
- **Search**: dynamic programming over (beats played, place in the song), from the song's start to its last beat
  and its tail. Playing on costs nothing; a jump costs `jumpCost` + 3 × (1 − similarity), +0.6 off the downbeat
  (same beat of the bar), +4 when it breaks the bar (only taken when no whole-bar path lands within the
  tolerance). Jumps are never into or out of the first `keepIntroBars` and last `keepOutroBars` bars (one each for
  a short song), so intro and outro play whole. The cheapest ending within `toleranceBeats` of the target wins
  (a quarter of a jump's cost added per beat away from the target); with none in reach, the nearest (shorter than
  the intro and outro together: the shortest there is, `withinTolerance` false). The same input always gives the same plan.
  The song already fitting within half a beat: played as it is. Up to ~20× the song (`tooLong` beyond).
- **Applying**: the clip (or every piece of an earlier remix: a group of touching clips of the same file on one
  track, so re-remixing starts again from the whole song) is replaced on its track by one clip per segment from the
  music's start (the in mark for `.marks`), on frames (each edge at the frame nearest its exact time, so rounding
  never adds up), grouped (Groups.swift), each join a `.crossDissolve` `transitionIn` (the audio crossfades through
  the clips' handles, CompositionBuilder's transition lanes). The pieces keep the clip's volume, mute and sound
  effects (new effect ids), the first its fade in and the last its fade out; keyframes don't carry over.
  `noRoom` when other clips on the track are in the way (nothing changes). Only sound clips on audio tracks
  playing forwards at normal speed (`notMusic`); a video's linked sound must be unlinked first. The file's beat
  grid is used, or found and kept on it in the same undo step. Nothing new is saved: a remix is ordinary clips.

Action (category Audio): `audio.remix` (to: videoEnd / playhead / marks; videoEnd), background.

### Suggested interface (ChatGPT's side)
- "Remix…" in a music clip's menu and the audio inspector (enabled per `canPerform("audio.remix")`). A compact
  sheet: "End at" segmented control (End of video / Playhead / Marks, `MusicRemixEnd`), the length it gives from
  `remixRange` ("0:42 → 0:30"), a "Crossfade" picker (Short / One beat / None) and, folded away, "Keep intro" and
  "Keep ending" steppers (bars). Remix runs with the `audioAnalysis` bar and Cancel.
- After it: the pieces show as one group with small seam marks at the joins (the pieces' starts); a toast "Remixed
  to 0:30.2 (2 edits)" from the returned plan (`duration`, `jumps.count`), and `message` when the song can't reach
  the length. Selecting a piece and choosing Remix again re-remixes from the whole song. Dragging the group's end
  edge could offer "Remix to here" (`remixMusic(to: .endingAt(time))`).

## Gaming effects, transitions and background removal (Core: GamingEffects.swift, GamingTransitions.swift, EffectPresets.swift; engine: Effects/GamingEffectRenderer.swift, Effects/TransitionRenderer.swift, Effects/BackgroundRemoval.swift, Effects/GamingKernels.metal, EditorModel+EffectPresets.swift)

For gaming clips and short edits (montages, hits, beat cuts). All of it is ordinary effects and transitions: added,
reordered, switched off and keyframed with the names above (`addEffect`, `setEffectParameter`, `setKeyframing`,
`setTransition`…). Whatever moves by itself (a shake, a glitch, a pulse at a rate) is worked out from the clip's
source time and the effect's seed only (`EffectMotion`), so the preview and the export draw the same frame.

### Effects
```swift
extension EffectKind {
    // new cases
    case cameraShake, rgbSplit, glitch, zoomPunch, flash, vhs, radialBlur, mirror, kaleidoscope, outlineGlow
    case lensDistortion, posterize, invert, letterbox, removeBackground
    case unsupported                               // saved by a newer version: kept as saved, draws nothing
    public static let gaming: [EffectKind]          // the new ones, in menu order
    public func options(_ key: String) -> [String]? // settings that are a choice: show a picker, values 0, 1, 2…
}
public struct Effect { public private(set) var savedKind: String? }   // the name an `unsupported` effect was saved with
public enum EffectMotion {                          // the numbers moving effects use (tested in Core)
    public static func pulse(at: Time, rate: Double, decay: Double) -> Double
    public static func shake(at: Time, amount: Double, frequency: Double, rotation: Double, seed: Double) -> (x: Double, y: Double, degrees: Double)
    public static func glitchStep(at: Time, rate: Double, seed: Double) -> UInt64
}
```
Parameters (key: range, default, unit). "px" are pixels at a 1080-high frame, as for the others.
- cameraShake "Camera shake": amount 0...200, 24, "px"; frequency 0.5...30, 12 (moves a second); rotation 0...15, 1.5, "°"; seed 0...999, 1. Smooth noise, zoomed just enough that no edge shows.
- rgbSplit "RGB split": amount 0...100, 8, "px"; angle 0...360, 0, "°" (red one way, blue the other)
- glitch "Glitch": intensity 0...1, 0.5; blockSize 4...200, 48, "px"; blockShift 0...200, 40, "px" ("Block displacement"); sliceShift 0...400, 60, "px" ("Slice offset"); colorJitter 0...60, 10, "px"; rate 1...30, 12 (changes a second); seed 0...999, 1
- zoomPunch "Zoom punch": amount 0...1, 0.2 (extra scale); rate 0...8, 2 (punches a second; 0 = no pulse of its own, keyframe `amount` instead); decay 1...30, 8; blur 0...1, 0.5 (zoom blur by how fast the scale changes: a velocity zoom)
- flash "Flash": amount 0...2, 1; rate 0...8, 1 (0 = steady, keyframe `amount`); decay 1...40, 12; bloom 0...1, 0.5
- vhs "VHS": amount 0...1, 0.6; scanlines 0...1, 0.5; lines 60...1080, 270; bleed 0...20, 4, "px"; noise 0...1, 0.3
- radialBlur "Radial blur": amount 0...200, 30, "px"; centerX, centerY −0.5...0.5, 0 (fractions of the picture from its centre, y down)
- mirror "Mirror": mode 0...4, 0 — options "Left to right", "Right to left", "Top to bottom", "Bottom to top", "Four ways"
- kaleidoscope "Kaleidoscope": segments 2...16, 6; angle 0...360, 0, "°"
- outlineGlow "Outline glow": width 0...40, 6, "px"; glow 0...100, 24, "px"; intensity 0...2, 1; hue 0...360, 190, "°"; saturation 0...1, 0.9; brightness 0...1, 1. Drawn around what the picture covers, so put it after Remove background (or Chroma key / masks); a full picture gets nothing.
- lensDistortion "Lens distortion": amount −1...1, 0.35 (above 0 fisheye, below 0 pinch); zoom 0.5...2, 1.1
- posterize "Posterize": levels 2...32, 6
- invert "Invert": amount 0...1, 1
- letterbox "Letterbox": ratio 1...4, 2.39 (width / height); opacity 0...1, 1. Bars only when the picture is taller than that shape. It is on the clip's own picture: for bars over the whole frame, put it on an adjustment layer.
- removeBackground "Remove background": subject 0...1, 0 — options "People", "Any subject"; feather 0...50, 3, "px" ("Edge feather"); background 0...2, 0 — options "See-through", "Blur", "Colour"; blur 0...100, 30, "px"; hue 0...360, 120, "°"; saturation 0...1, 1; brightness 0...1, 0.8 (the colour background)

Saved files: an effect kind a version doesn't know opens as `.unsupported` (its name in `savedKind`, its settings
kept) and is written back unchanged, so a project made on a newer iPad still opens, and survives saving, on an older
one; it draws nothing and its settings can't be changed (`addEffect(.unsupported)` is refused). `EffectKind` decoded
on its own maps an unknown name to `.unsupported` too. App versions from before this change can't open a project
with the new effects (they never could open unknown kinds); the Windows app keeps effects as they are and is not
affected.

### Background removal (engine: Effects/BackgroundRemoval.swift)
- People: `VNGeneratePersonSegmentationRequest`, level `.fast` in the preview (picture made at most 512 pixels long
  for it) and `.accurate` for export and thumbnails (up to 1024). `subject` "Any subject" uses
  `VNGenerateForegroundInstanceMaskRequest` (iOS 17, all instances in one mask), falling back to people when it
  finds nothing. Export is told apart by `CompositionBuilder.build` without a `media` resolver
  (`FrameInstruction.finalQuality`, `EffectRenderer.Context.finalQuality`).
- The mask is scaled to the picture, feathered (Gaussian, feather / 2), and the picture is blended with
  `CIBlendWithMask` over clear (the tracks below show through), itself blurred, or a colour.
- Masks are kept (`MaskCache`, 150 frames, shared by preview and export; the preview also uses an export's sharper
  mask of the same frame) per clip, media, stabilisation, the effects before this one, frame time and size. Not kept
  on adjustment layers and compound clips (their picture is what other clips draw).
- Performance: Vision runs synchronously on the compositor's queue for every frame not in the cache: drawing the
  small picture for it makes the graphics chip finish first, then the model runs. The fast level is a few
  milliseconds a frame on recent devices; the accurate level can be tens of milliseconds, so exports with it are
  slower than real time. Playback may drop frames on older devices with several cut-outs at once; the preview
  quality setting doesn't make Vision cheaper (its input is capped already). Frames are cut out one by one, so edges
  can shimmer a little; feather hides most of it.

### Transitions
```swift
extension TransitionKind {
    // new cases (directions are the way the pictures move)
    case zoomIn, zoomOut, spin, glitch, flash, lightLeak, lumaFade
    case whipPanLeft, whipPanRight, whipPanUp, whipPanDown
    case slideLeft, slideRight, slideUp, slideDown
    case pushLeft, pushRight, pushUp, pushDown
    public static let older: [TransitionKind]       // the five every version has
    public var olderKind: TransitionKind              // what a version without this kind shows
    public var direction: TransitionDirection?        // .left/.right/.up/.down for whip pans, slides, pushes
    public var defaultEasing: Easing                  // older kinds .linear; slides/pushes .easeOut; glitch, luma fade .linear; the rest .easeInOut
    public var suggestedDuration: Time                // 0.4 s whip pans, glitch, flash; 0.5 s zooms, spin, slides, pushes; 1.2 s light leak; else 1 s
    public static func ease(_ x: Double, _ easing: Easing) -> Double   // 0…1; hold plays as a cut in the middle
}
public enum TransitionDirection: String, Codable, CaseIterable, Sendable { case left, right, up, down; public var vector: (x: Double, y: Double) }
public struct Transition {
    public var kind: TransitionKind
    public var duration: Time
    public var easing: Easing                         // new: kind.defaultEasing unless given
    public init(kind: TransitionKind = .crossDissolve, duration: Time = Time(seconds: 1), easing: Easing? = nil)
}
// PlayedTransition and RenderSegment.LayerTransition gain `easing` and `easedProgress(at:)` (what is drawn by).
```
- What each does: zoom in / out (both clips zoom through the cut with a zoom blur, the incoming one fading in over
  the outgoing near the cut); spin (half a turn out, half in, with a spin blur and a little zoom); whip pan (both
  pictures slide a whole frame with a motion blur that peaks at the cut); slide (the incoming slides over the
  outgoing); push (both slide); glitch (a hard cut hidden by a glitch and RGB split that peak at the cut); flash
  (to white at the cut with bloom); light leak (a dissolve under two warm lights crossing the frame, made from
  gradients); luma fade (the incoming shows from its brightest parts to its darkest).
- Played transitions: both clips are in the frame's layers (`RenderSegment.Layer.transition`, the outgoing first) and
  play from two lanes per track (`CompositionBuilder`), each held at its edge frame past its own end; the compositor
  draws each placed picture through `TransitionRenderer.apply(_:kind:role:progress:size:time:)` (nil = not drawn).
  The easing now applies to the older kinds too (linear unless set).
- Saved files: the older kinds are saved exactly as before (`{"kind": …, "duration": …}`). A new kind is saved with
  `kind` set to `olderKind` and the real one in `style` (e.g. `{"kind": "wipeRight", "style": "whipPanRight", …}`),
  so the Windows app and older versions open it as that older kind. `easing` is written only when it isn't the
  kind's default. An unknown `style` falls back to `kind`; an unknown `kind` opens as a cross dissolve.

### Presets
```swift
public struct EffectPreset: Identifiable, Hashable, Codable, Sendable {
    public struct Key { public var offset: Time; public var value: Double; public var easing: Easing }
    public struct Item { public var kind: EffectKind; public var values: [String: Double]; public var keyframes: [String: [Key]] }
    public var id: String; public var name: String; public var items: [Item]
    public var speedRamp: SpeedRampPreset?             // video clips only; saved presets without it decode
    public var isTimed: Bool                           // has keyframes or a slow-mo hit: placed at the playhead
    public static let gamingPack: [EffectPreset]
    public static let builtIn: [EffectPreset]
    public static func builtIn(_ id: String) -> EffectPreset?
}
extension Project {
    @discardableResult
    public mutating func applyEffectPreset(_ preset: EffectPreset, to clipID: UUID, at time: Time) throws -> [Effect]
}
```
Built in (id, name): hitShake "Hit shake", glitchHit "Glitch hit", velocityPunch "Velocity punch", flashHit
"Flash hit", beatPulse "Beat pulse", cinematicBars "Cinematic bars", vhsTape "VHS tape", fisheyeCam "Fisheye cam",
neonCutout "Neon cut-out". Then the gaming pack (`EffectPreset.gamingPack`, also in `builtIn`): hitFlashShake "Hit flash +
shake", slowMoPunch "Slow-mo punch" (with a slow-mo hit ramp), slowMoCinematic "Slow-mo cinematic" (ramp, bars,
vignette, grain), cinematicLook, retroVhsGlitch, glitchTransition (glitch, RGB split and a flash peaking 0.2 s in),
headshotPop, dreamGlow, invertFlash, warpSpeed, dizzyCam, bodycam, retroArcade, posterPop, beatFlash, mirrorSplit,
kaleidoTrip (turning), dashBlur, replayLook, heartbeat, powerUp (glow and zoom building for a second to a flash),
rgbWobble, screenTear. A preset's `speedRamp: SpeedRampPreset?` is put on video clips after the effects (whose
keyframes are on media time, so they stay on the same moment as the clip stretches), as one edit; other clips get
the effects alone. A slow-mo hit slows around where the preset is put, so such a preset `isTimed`. The effects go after the clip's own; keyframes start at `time` (snapped to frames; one
outside the clip counts as its nearest end) and stop at the clip's end. Refused on sound clips, locked tracks and
empty presets.

EditorModel (App/Sources/Engine/EditorModel+EffectPresets.swift):
```swift
@discardableResult func applyEffectPreset(_ preset: EffectPreset, to clipID: UUID? = nil) -> Bool   // selected clip, at the playhead; one undo step named after the preset
@discardableResult func setTransitionEasing(_ easing: Easing, for clipID: UUID) -> Bool             // one undo step "Transition"
```
Suggested interface: a "Gaming" group in the Effects browser (`EffectKind.gaming`), a Presets row above it
(`EffectPreset.builtIn`), pickers for settings with `options`, and in the transition picker the new kinds (with
`suggestedDuration` as the starting length) and an easing menu (`Easing.presets`) calling `setTransitionEasing`.
## Text-based editing, shapes and stickers (Core: Transcript.swift, TranscriptEdits.swift, Graphics.swift, GraphicTemplates.swift, StillAnimation.swift; engine: Transcripts.swift, EditorModel+Transcripts.swift, EditorModel+Graphics.swift, GraphicRenderer.swift, AnimatedImages.swift)

### Transcripts and editing from the text (like Premiere's Text panel)
Each media file with sound is transcribed once, with the same speech recogniser as the captions, heard alone (no
music or other clips). Its words are timed in the FILE's own time and kept beside the project (the project's
`Transcripts/<media id>.json`). Correcting words adds no Undo step. The timeline's words are worked out
from them through every clip's timing (speed, ramps, reverse, `Clip.timelineTime(atSource:)`), so they follow every
edit. A word counts in a clip when at least half of it is in the clip's piece of the file. Words come from clips
whose sound plays: sound clips and video clips that play their own sound (a linked picture gives its words once,
through its sound clip); muted clips and freeze frames give none; compound clips aren't looked into.

**iOS transcript metadata.** The optional `sourceMediaFile` stores the copied filename for this media ID.
Relink, Undo, Redo and version restore switch the words and microphone choice together. Older records without
a filename use the current media item. A trimmed archive retimes the words and binds them to the trimmed
filename. Importing missing media or a project-only archive sets the matching binding to `""` (offline).

`sourceAudioStreams` holds unique, nonnegative, zero-based stream indices in ascending order. An empty list
is invalid. Without this field the app selects likely voice tracks automatically, falling back to all tracks.
`microphoneChoiceConfirmed` records an explicit choice and requires a saved list. Transcription, speaker
detection and censor audio replacement check each selected index against the media and loaded tracks.
They reject a changed track ID at that position. Legacy tracks with a missing or zero ID get index checks only.

```swift
// Core
public struct TranscriptWord { text; start; duration; confidence: Double; speaker: Int? }   // file time
public struct Transcript { mediaID; locale: String; words: [TranscriptWord]; speakers: [String]
                           text; turns: [SpeakerTurn]
                           func sourceRange(words: ClosedRange<Int>, frameRate:, mediaLength:) -> TimeRange? }
public struct TimelineWord: Identifiable { text; range: TimeRange; clipID; trackID; mediaID; index; confidence; speaker }
Project.timelineWords(_ transcripts: [UUID: Transcript], audibleOnly: Bool = false) -> [TimelineWord]
Project.timelineRange(of words: [TimelineWord], _ run: ClosedRange<Int>) -> TimeRange?   // on whole frames
Project.extract(ranges: [TimeRange], tracks: [UUID]? = nil) throws -> [TimeRange]   // ripple delete, merged, on frames
Project.lift(ranges: [TimeRange], tracks: [UUID]? = nil) throws -> [TimeRange]      // leaves gaps
Project.insertSourceRange(media:range:mode:at:videoTrack:audioTrack:) throws -> [Clip]  // a three-point edit
Project.findFillers(in: [TimelineWord], settings: FillerSettings, quiet: [TimeRange]?) -> [TranscriptCut]
Project.searchTranscript(_ query: String, in: [TimelineWord]) -> [TimeRange]
TranscriptSearch.matches(_ query: String, in words: [String]) -> [ClosedRange<Int>]
Waveform.quietStretches(below: Double, minLength: Time) -> [TimeRange]
FillerSettings(language: "en", fillers: [code: [words or phrases]], removeFillers, removePauses,
               minPause: 1 s, keepPause: 0.25 s, quietLevel: 0.03)          // defaultFillers: en, nl, fr, de, es, it, pt
TranscriptCut { reason: .filler / .pause; range (timeline, frames); text; words: ClosedRange<Int>? }

// Engine (EditorModel); word runs are index ranges into `timelineTranscript` as it is at the call
let transcripts: TranscriptStore                 // observe: `all` [media id: Transcript]
let transcriptProgress: CaptionProgress           // observe: fraction 0…1, isRunning
func transcript(of mediaID: UUID) -> Transcript?
var timelineTranscript: [TimelineWord]
var untranscribedMedia: [UUID]
@MainActor func transcribe(mediaID: UUID, locale: Locale = .current) async -> Bool
@MainActor func transcribeTimeline(locale: Locale = .current) async -> Bool   // every file not done yet
func cancelTranscription()
func correctTranscriptWord(mediaID:index:to:)    // fix a misheard word (not an undo step)
func renameSpeaker(mediaID:speaker:to:)
func transcriptWordIndex(at: Time, in: [TimelineWord]) -> Int?   // the word being said, for highlighting
func markTranscriptRange(_ words: ClosedRange<Int>)              // in and out around them ("Mark words")
func deleteTranscriptRange(_ words: ClosedRange<Int>, tracks: [UUID]? = nil) -> Bool   // "Delete words"
func deleteTranscriptRanges(_ runs: [ClosedRange<Int>], tracks: [UUID]? = nil) -> Bool
func liftTranscriptRange(_ words: ClosedRange<Int>, tracks: [UUID]? = nil) -> Bool     // "Lift words"
func insertSourceWords(_ words: ClosedRange<Int>, of mediaID: UUID, at: Time? = nil,
                       mode: SourceEditMode = .insert) -> Bool          // indices into that file's Transcript.words
@MainActor func fillerPreview(settings: FillerSettings) async -> [TranscriptCut]
func removeFillers(_ cuts: [TranscriptCut]) -> Bool                    // "Remove fillers", one undo step
@MainActor func removeFillers(settings: FillerSettings) async -> Bool  // preview and apply in one go
func searchTranscript(_ query: String) -> [TimeRange]
func transcriptMatches(_ query: String) -> [ClosedRange<Int>]          // for highlighting in the text
```
Rules: cuts are widened to whole frames (a word's start floored, its end rounded up), merged where they touch, and
cut from the last to the first. Every unlocked track is cut (or only `tracks`), and the tracks of clips linked to
what is cut, so picture and sound stay together; a locked one there refuses the edit (`trackLocked`). Deleting keeps
the playhead on the same moment (`Project.timeAfterCuts`). Fillers are matched as whole words or phrases ("you
know"), case and punctuation ignored, and cut without biting into the words either side. A pause is a gap between
words of at least `minPause`, kept `keepPause` long, and only where the waveform is also quiet (below
`quietLevel`); without words, quiet stretches alone. "like" and "so" are words too: the preview lets them be
unticked.

Suggested interface (ChatGPT's side): a "Text" panel beside the timeline (a sheet on iPhone): a "Transcribe" button
(language picker, `transcriptProgress` bar with Cancel) while `untranscribedMedia` isn't empty; then the words as
flowing text in paragraphs per speaker, the word being said highlighted while playing (`transcriptWordIndex`),
tapping a word seeks there (`word.start`), low-confidence words (< 0.5) underlined. Dragging across words selects
a run; its menu: Delete (ripple), Lift (gap), Mark in/out, Copy text. A search field with previous/next and the
match count (`transcriptMatches`). "Remove fillers and pauses…" opens a sheet with the language, the filler list
(editable chips), the pause length slider (0.3…3 s), then a preview list of `TranscriptCut`s with ticks and their
times, and "Remove n" (`removeFillers(_:)` with the ticked ones). In the source viewer, the file's own transcript
with the same selection, and Insert / Overwrite buttons (`insertSourceWords`). Long-press a word to correct it.

### Shapes and graphics
A graphic is a title clip (media kind `.title`, no file) with `Clip.graphic`: its shapes, drawn under the title's
words. Moving, trimming, transform, opacity, keyframes, effects, masks and blend modes work as on any title, and the
title's words sit on top (a button's label). Shapes are placed like a transform: `x`, `y` from the centre in frame
widths and heights, `width` in frame widths, `height` in frame heights; the clip's transform moves them together.

```swift
public enum ShapeKind { rectangle, roundedRectangle, ellipse, line, arrow, polygon, star }   // .title, .isOpen
public enum GraphicParameter { x, y, width, height, rotation, cornerRadius, strokeWidth, reveal, opacity }
    // .title, .range, .defaultValue; cornerRadius: share of the shorter side 0…0.5; strokeWidth: frame heights
    // 0…0.2; reveal 0…1 shows it from its left edge (a progress bar)
public struct GraphicShape { id; kind; parameters: [String: Animatable]; sides (3…24); innerRatio (star);
                             fill: RGBA?; gradient: GraphicGradient?; stroke: RGBA?; shadow: GraphicShadow?;
                             arrowHead; revealFollowsClip: Bool
                             func value(_: GraphicParameter, at sourceTime: Time) -> Double
                             mutating func set(_: GraphicParameter, _ value: Double) }
public struct GraphicGradient { colors: [RGBA]; angle: Double (degrees); radial: Bool }
public struct GraphicShadow { color; radius; offsetX; offsetY }        // frame heights
public struct GraphicCounter { mode: .countdown / .countUp; format: .seconds / .minutesSeconds /
                               .hoursMinutesSeconds; from: Time?; prefix; suffix }   // replaces the words each frame
public struct GraphicContent { shapes: [GraphicShape]; counter: GraphicCounter?
                               static func shape(_ kind: ShapeKind, fill: RGBA? = .white) -> GraphicContent }
public var graphic: GraphicContent?                                    // on Clip
// Core (Project)
func isGraphic(_ clip: Clip) -> Bool
mutating func insertGraphic(_:title:name:inTrack:at:duration:mode:) throws -> Clip
mutating func setGraphic(_ clipID: UUID, _ content: GraphicContent?) throws     // GraphicError.notAGraphic
mutating func setShapeParameter(_:of:in:to:at:) throws                 // as setEffectParameter
mutating func setShapeKeyframing(_ on: Bool, parameter:of:in:at:) throws
mutating func setShapeKeyframeEasing(_:_:of:in:at:) throws
mutating func removeShapeKeyframe(_:of:in:at:) throws
// Engine (EditorModel)
func addGraphic(_ content: GraphicContent, title: TitleContent? = nil) -> Bool   // "Add graphic", at the playhead
var selectedGraphic: GraphicContent?
func setSelectedGraphic(_ content: GraphicContent)                     // "Edit graphic"; drag: beginDrag/endDrag
func setShapeParameter(_:of:in:to:) -> Bool                            // keyframe at the playhead when animated
func setShapeKeyframing(_ on: Bool, _:of:in:) -> Bool
func setShapeKeyframeEasing(_:_:of:in:at:) -> Bool
func removeShapeKeyframe(_:of:in:at:) -> Bool
```

### Templates (Core: GraphicTemplates.swift, GraphicTemplateLayout.swift, GraphicTemplateLibrary.swift)
`GraphicTemplate` is a library of 39 original designs made only of shapes and titles, in eight groups
(`TemplateCategory`, `title` to show):

- Lower thirds: `lowerThird` (dark bar, accent stripe), `lowerThirdNeon` (glowing outline, second colour line),
  `lowerThirdSplit` (name block in the accent, role block under it), `lowerThirdMinimal` (a short line and words, no
  box), `lowerThirdBadge` (a hexagon badge with a tag, name and handle).
- Social: `subscribeButton`, `followReminder` (pill with a spinning star, channel under it), `likeSubscribeBar`
  (three pills popping in turn: a row on wide frames, one above the other on tall ones), `socialHandle`.
- Gaming: `killFeed`, `killFeedStack` (up to three rows, each a moment later), `scoreboard` (two teams, two scores,
  a round pill), `roundBanner` (a band across the frame), `punchTitle` (a big word on a spinning star burst: "GG",
  "ACE", "CLUTCH!" style), `victoryBanner` (slanted stripes sliding in, a score), `clipOfTheWeek`, `highlightTag`,
  `playerCard` (name, title, stats).
- Timers: `countdown` (ring, seconds to 0 at the clip's end), `countdown321` (big numbers, the ring beats every
  second), `countUpTimer` (a clock pill with a label), `progressBar` (fills over the clip; along the top on tall
  frames), `startingSoon` (a full screen with a minutes:seconds countdown).
- Badges and alerts: `liveBadge` (red pill, blinking dot), `chatBubble` (name and message, broken into lines that
  fit the bubble, typed in), `followerAlert`.
- Titles: `introTitle`, `introTitleBold` (accent wipe, slanted block), `chapterHeader`, `sectionDivider`,
  `quoteCard`.
- Frames and screens: `facecamFrame`, `webcamNeon`, `webcamCorners` (corner brackets), `webcamNamePlate` (4:3
  camera frames: in a corner of wide and square frames, across the top of tall ones), `endScreen` (two 16:9 places
  for videos, a subscribe button and a title; side by side, or stacked on tall frames).
- Callouts: `arrowCallout`, `circleCallout`, `emojiReaction` (an emoji on a burst, a caption).

Each has `title`, `category`, `tags` (lower-case words to find it by), `defaultDuration` (nil: to the end of the
timeline: the progress bar, timer and camera frames), `referenceDuration` (the length its moves are designed for),
`defaultAccent` and `defaultSecondary`, and `fields`: the words it takes (`TemplateField`: `id`, `title` for a form,
`defaultValue`, `multiline`). Field "text" and "detail" are `TemplateOptions.text` and `detail` (an empty one shows
nothing); the others are `TemplateOptions.fields[id]` (a missing one shows its default). `TemplateOptions` also has
`accent`, `secondary` (nil: the template's own) and `fontName`; `options[field: id]` reads and writes any field;
`TemplateOptions.defaults(for:)` fills them all. Options saved before `secondary` and `fields` still decode.

`GraphicTemplate.all(in:)` lists a group; `GraphicTemplate.search(_:in:)` finds templates whose title, group or tags
hold every word typed (case and accents ignored, word starts), title matches first.

**Layout for any frame.** A template is designed in units of the frame's shorter side, from its centre, so its
boxes and letters are the same size in pixels in 16:9, 9:16 and 1:1, and it stays inside the frame's safe area
(`TemplateAspect` from the frame's width / height: above 1.3 landscape, below 0.77 portrait, else square). Tall
frames keep clear of the apps' buttons and captions (the bottom 0.42 and top 0.2 short sides). Boxes grow with their
words, long words get smaller (down to a quarter) to fit, and some designs re-arrange (the like bar stacks, the end
screen stacks, camera frames move to the top). `Project.addTemplate` uses the project's shape; `parts` takes any.

**Length.** `parts(_:aspect:duration:)` scales every move in and out with the template's length: their own time at
`referenceDuration`, stretched from half to twice as long, and at most a third of the length each, so in and out
never meet. Shapes come in and go out by keyframes on their own numbers (reveal, opacity, width and height with a
little overshoot, position, rotation); words by their `TitleAnimation`. Beats on the clock (the 3-2-1's ring, the
live dot) stay one a second. A template is a few ordinary clips: each part on a video track of its own above the
lowest one (new tracks on top where none is free), at the same place and length, linked, so they move and trim
together and each stays editable; with `nest`, one compound clip. `TemplatePart.field` says which field a part's
words come from.

```swift
public enum GraphicTemplate { …39 cases…; title; category: TemplateCategory; tags: [String]; fields: [TemplateField]
    defaultDuration: Time?; referenceDuration: Time; defaultAccent: RGBA; defaultSecondary: RGBA
    static func all(in: TemplateCategory) -> [GraphicTemplate]
    static func search(_ query: String, in: TemplateCategory? = nil) -> [GraphicTemplate]
    func parts(_ options: TemplateOptions, aspect: Double = 16 / 9, duration: Time? = nil) -> [TemplatePart] }
public enum TemplateCategory { lowerThirds, social, gaming, timers, badges, titles, frames, callouts; title }
public enum TemplateAspect { landscape, portrait, square; ratio; title ("16:9"…); init(ratio:) }
public struct TemplateField { id; title; defaultValue; multiline }
public struct TemplateOptions { text; detail; accent; fontName; secondary: RGBA?; fields: [String: String]
    subscript(field id: String) -> String?; static func defaults(for:) -> TemplateOptions }
public struct TemplatePart { name; title; graphic; transform; field: String? }
Project.addTemplate(_ template: GraphicTemplate, options: TemplateOptions? = nil, at: Time, duration: Time? = nil,
                    nest: Bool = false) throws -> [UUID]
EditorModel.graphicTemplates: [GraphicTemplate]
EditorModel.templateCategories: [TemplateCategory]; EditorModel.graphicTemplates(in:); EditorModel.searchTemplates(_:in:)
func templatePreview(_ template: GraphicTemplate, options: TemplateOptions? = nil, duration: Time? = nil) -> [TemplatePart]
func addTemplate(_ template: GraphicTemplate, options: TemplateOptions? = nil, duration: Time? = nil,
                 nest: Bool = false) -> Bool                           // at the playhead, the first part selected
```

### Stickers and moving pictures
Pictures were imported already (still: `kind == .image`); a transparent PNG keeps its alpha. Animated GIF, APNG,
animated WebP and HEIC sequences now import as pictures with `MediaItem.animation: StillAnimation?`
(`frameDurations`, `loopCount` 0 for ever, `loopLength`, `frameIndex(at:)`): like any picture they can be any
length, and their frames play by the clip's own clock (`Clip.sourceTime(at:)`: a split clip goes on where it was;
speed plays them faster), looping as the file says. `Project.animationFrame(of:at:)` gives the frame shown.

Suggested interface: an "Add" menu with Title, Shape (the seven kinds as icons), Template (a search field, the groups as
tabs and a grid of previews, then a form with the template's `fields`, accent and second colour, and a "Keep together as one clip" switch for
`nest`), and Sticker (the photo picker or Files, pictures only). The inspector of a graphic: a shape list (add,
remove, reorder; tap to edit), per shape the kind, fill colour or gradient (two colours, angle, radial switch),
stroke colour and width, corner radius (rounded rectangle), sides and inner ratio (polygon, star), shadow, and
sliders for position, size, rotation, opacity and reveal, each with a keyframe diamond as in Effect Controls; for
a countdown the mode, format and start. Draw a graphic clip on the timeline with a small shape icon and its media
name; a moving picture with a "GIF" badge.

## Scene edit detection, replace with clip and layouts (Core: SceneDetection.swift, ReplaceClip.swift, Layouts.swift; engine: Analysis/SceneAnalysis.swift, EditorModel+Scenes.swift, EditorModel+Layouts.swift)

### Scene edit detection (like Premiere's)

Finds the cuts between shots inside one video (a stream recording, a download, a finished edit) and splits the clip
there, marks them, makes a subclip of each shot in a new bin, or lists the shots of a media item for the source
viewer.

```swift
// Core
public struct SceneDetectionSettings { sensitivity: Double /* 0…1, 0.5 */, minimumShot: Time /* 0.5 s */, suppressFlashes: Bool /* true */
                                       static let standard; static let minimumShotRange: ClosedRange<Double> /* seconds 0…10 */ }
public struct SceneCut { time: Time /* media time of the new shot's first frame */; strength: Double /* 0…1 */ }
public struct SceneSignal: Codable     // per frame of a stretch of one media file: change from the frame before, flash measure
    func cuts(_ settings, in: TimeRange?) -> [SceneCut];  func shots(_ settings, in: TimeRange?) -> [TimeRange]
public struct SceneSignalBuilder       // add(time:histogram:) per frame in order, finish() -> SceneSignal
extension Project {
    func sceneCutTimes(in clipID: UUID, cuts: [Time] /* media times */) -> [Time]   // timeline times inside the clip
    mutating func splitAtSceneCuts(_ clipID: UUID, cuts: [Time]) throws -> [UUID]   // pieces in order; linked sound too
    mutating func addSceneMarkers(for clipID: UUID, cuts: [Time], color: MarkerColor = .orange) throws -> [Marker]  // "Scene 2"…
}

// EditorModel
model.detectScenes(in: clipID, settings: .standard, split: true, markers: false, subclips: false) async -> Bool   // one undo step
model.analyseScenes(in: clipID) async -> Bool          // read only, for a dialog that previews the cuts first
model.sceneCuts(in: clipID, settings:) -> [Time]?      // timeline times, instantly, once read (nil: not read yet)
model.detectScenes(inMedia: mediaID, settings:) async -> [TimeRange]?   // the shots of a whole media item
model.sceneShots(inMedia: mediaID, settings:) -> [TimeRange]?           // instantly, once read
model.markShot(_ shot: TimeRange, of: mediaID) -> Bool // source in/out = the shot, then edit.insert / edit.overwrite
model.makeShotSubclips(of: mediaID, settings:) async -> (bin: UUID?, subclips: [UUID])?  // reads, then a subclip per shot
model.makeShotSubclips(of: mediaID, shots: [TimeRange]) -> (bin: UUID?, subclips: [UUID])?  // shots already found/picked
EditorModel.shotBinName(mediaName) -> String           // "<media> shots"
model.analysis  // kind == .scenes while reading (clipID: the clip's id, or the media item's); model.cancelAnalysis()
```

- How it decides: the engine reads every frame of the file at 64 pixels (in the background, cancellable) and counts
  each frame's colours per quarter of the picture. A frame is a cut where its change from the frame before is above
  a floor, bigger than its neighbours', and far above the changes in the second around it (so a moving camera or
  busy action raises the bar there). A camera flash or one-frame glitch (the picture from before comes back within
  0.3 s) is not a cut, and cuts closer than `minimumShot` keep only the strongest. Fades and dissolves between
  shots are not found (only hard cuts).
- What was read is kept per media file (`Analysis/scenes-<media id>.json` in the project), so moving the sensitivity
  slider afterwards is instant (`sceneCuts`, `sceneShots`), and so is detecting again on another clip of the same
  file.
- Splitting is one undo step and cuts the linked sound clip too; effects, keyframes and everything else stay on
  each piece. Premiere's "subclips in a bin": `subclips: true` (a clip: the shots it plays) or `makeShotSubclips`
  (a whole media item) makes a subclip of each shot, "<media> shot 1", "… shot 2", in a new bin "<media> shots"
  next to the media in the Project panel (`Project.makeSubclips(of:ranges:names:inNewBin:addedAt:)`, Bins.swift),
  in the same undo step ("Make subclips from shots" when it is the only thing done). A video of one shot makes
  none. `markShot` still sets the media item's in and out marks to one shot, to insert it without a subclip.

Suggested interface (ChatGPT's side): "Scene Edit Detection…" in the clip's menu opens a sheet with a sensitivity
slider (0…1), "Shortest shot" (seconds), "Ignore flashes", and checkboxes "Cut at each scene change", "Add
markers" and "Make subclips in a new bin". Pressing Analyse calls `analyseScenes`, shows the bar from `model.analysis` with Cancel, then draws the
cuts from `sceneCuts(in:settings:)` on the clip as the slider moves; Apply calls `detectScenes(in:settings:split:markers:subclips:)`
(no new reading). In the source viewer, a "Scenes" button lists `detectScenes(inMedia:)` as thumbnails; tapping
one calls `markShot` and seeks there; "Make subclips" there calls `makeShotSubclips(of:shots:)`. The Project
panel's item menu can offer "Make subclips from scenes" (`makeShotSubclips(of:settings:)`).

### Replace with clip (like Premiere's)

A timeline clip shows another media item instead, keeping its place, length, effects, transform, keyframes, masks,
colour, speed, fades and transitions.

```swift
// Core
public enum ReplaceAlignment { case sourceIn /* the new media's in mark, else its start */, sameSourceTime,
                               match(sourceTime: Time, timelineTime: Time) /* Premiere's Match Frame */ }
public struct ReplaceReport { replaced: [UUID]; skipped: [UUID] }
extension Project {
    func canReplace(_ clipID: UUID, with mediaID: UUID) -> Bool
    mutating func replaceClipMedia(_ clipID: UUID, with mediaID: UUID, alignment: ReplaceAlignment = .sourceIn,
                                   linkedSound: Bool = true) throws -> [UUID]
    mutating func replaceMediaEverywhere(_ oldID: UUID, with newID: UUID) throws -> ReplaceReport
}

// EditorModel (one undo step each; false / nil with model.message when not possible)
model.canReplaceClip(_ clipID: UUID, with mediaID: UUID) -> Bool
model.replaceClip(_ clipID: UUID? = nil /* selection */, with: mediaID, alignment: .sourceIn, linkedSound: true) -> Bool
model.replaceClipMatchingFrame(_ clipID: UUID? = nil, with: mediaID, sourceTime: Time /* source viewer's playhead */) -> Bool
model.replaceMediaEverywhere(_ oldMediaID: UUID, with newMediaID: UUID) -> ReplaceReport?   // every timeline, nested too
```

- The clip keeps its length and speed, so the new media must have enough of itself (`noRoom`: "… is too short for
  the clip"); a start that would run past its end moves earlier to fit. Keyframes stay at the same place in the clip.
- A picture in place of a video plays at normal speed (no ramp or reverse). Stabilisation is taken off (it was
  worked out for the old picture); tracked masks keep their keyframes.
- Linked sound: the video's sound clip plays the new media's sound; a new media without sound takes the old sound
  clip away; music in place of a sound clip leaves the picture silent and unlinked. With `linkedSound: false` only
  the clip changes: it leaves its link group (the picture is silenced, the old sound plays on).
- Titles and adjustment layers can't be replaced or put in a clip's place. Replace everywhere skips clips on locked
  tracks or longer than the new media and says so in `message`.

Suggested interface: in the timeline, drag a media item from the browser onto a clip with a modifier (⌥ on iPad
with a keyboard, or a long press then "Replace") → `replaceClip(id, with:)`; the clip's menu "Replace with Clip ▸
From Source In / Same Media Time / Match Frame" (match: `replaceClipMatchingFrame` with the source viewer's
playhead). Disable entries where `canReplaceClip` is false. The media browser's item menu: "Replace Everywhere
with…" → `replaceMediaEverywhere`.

### Layouts: picture in picture, split screens, facecams

Sets the transform (position, scale, no turn) and a crop of clips on stacked video tracks. Everything is worked out
in the project's frame, so a vertical 9:16 project gets layouts that fit it.

```swift
// Core
public enum SplitLayout: CaseIterable { case sideBySide, stacked, threeColumns, threeRows, oneAndTwo, grid
    title, symbol, cellCount; static func twoUp(for: ProjectSettings) -> SplitLayout /* stacked when tall */
    func cells(frameWidth:frameHeight:options:) -> [LayoutCell] }
public struct LayoutCell { x, y, width, height /* shares of the frame from its top-left */ }
public enum LayoutCorner: CaseIterable { case topLeft, topRight, bottomLeft, bottomRight }
public enum LayoutShape: CaseIterable { case rectangle, rounded, circle }
public struct LayoutOptions { gap /* share of the shorter side, 0.01 */, margin /* 0 */, roundness /* 0…1 */,
                              fill: Bool /* crop to fill the cell, else whole picture inside */, slideIn: Time? }
    static let splitScreen, pictureInPicture /* margin 0.04, roundness 0.12 */
extension Project {
    func layoutCandidates(at: Time) -> [UUID]   // visible clips under a time, top track first
    func layoutPlacement(of: Clip, in: LayoutCell, region: PictureBox?, fill:, shape:, roundness:) -> LayoutPlacement  // preview
    func pictureInPictureCell(for: Clip, corner:, size:, region:, shape:, margin:) -> LayoutCell
    mutating func applySplitLayout(_: SplitLayout, to: [UUID], options:) throws
    mutating func applyPictureInPicture(_: UUID, corner:, size: Double = 0.33 /* of the frame's width */, options:) throws
    mutating func applyFacecam(_: UUID, face: PictureBox?, corner:, size: 0.28, shape: .rounded, options:) throws
    mutating func applyFacecamSplit(_: UUID, face: PictureBox, game: PictureBox?, faceShare: 0.4, options:) throws -> UUID
    mutating func resetLayout(_: UUID) throws
    static func isLayoutMask(_: Mask, of clipID: UUID) -> Bool
}

// EditorModel (one undo step each: "Split screen", "Picture in picture", "Facecam", "Facecam split", "Reset layout")
model.layoutCandidates: [UUID]                         // under the playhead
model.layoutCells(_ layout: SplitLayout, options:) -> [LayoutCell]   // for drawing the picker's icons and a preview
model.applySplitLayout(_ layout, clipIDs: [UUID]? = nil /* layoutCandidates */, options: .splitScreen) -> Bool
model.applyPictureInPicture(_ clipID: UUID? = nil, corner:, size: 0.33, options: .pictureInPicture) -> Bool
model.applyFacecam(_ clipID: UUID? = nil, face: PictureBox?, corner: .bottomLeft, size: 0.28, shape: .rounded, options:) -> Bool
model.applyFacecamSplit(_ clipID: UUID? = nil, face: PictureBox, game: PictureBox? = nil, faceShare: 0.4, options:) -> UUID?
model.resetLayout(_ clipID: UUID? = nil) -> Bool
model.suggestFaceBox(in: clipID, at: Time? = nil) async -> PictureBox?   // Vision: the largest face around the playhead, grown
```

- The crop is a plain rectangle (or ellipse for a circle) mask in the clip's own picture, so it moves and scales with
  the clip and the user can still fine-tune it in Masks. A layout replaces its own mask, and any plain crop like it
  (a rectangle or ellipse that cuts, isn't inverted, has no feather, turn or animation); other masks stay.
- Applying a layout clears the clip's position, scale and turn keyframes. `slideIn` adds two position keyframes:
  from beyond the frame's edge nearest the cell to the cell, easing out.
- `region` / `face` / `game` are `PictureBox`es in the clip's picture (centre and size in picture widths and heights,
  as masks and tracking): the part to keep. Nil: the middle.
- Picture in picture keeps the whole picture, `size` of the frame's width, `margin` from the corner. A facecam is
  cropped to the face box; a circle is square in pixels.
- Facecam split (gaming, vertical video): one recording with the webcam in it becomes the face across the top and
  the game below. The face comes from a silent, unlinked copy of the clip on a video track above it (a new track
  when none is free), so the sound plays once.
- Rounded corners and circles come from the mask. Borders and drop shadows aren't possible yet (they need an
  effect the compositor doesn't have).

Suggested interface: a "Layout" button in the inspector (or the clip's menu) opens a grid of layout icons drawn
from `layoutCells` (side by side, stacked, three, one + two, grid; picture in picture in each corner), with a gap
slider, a roundness slider, "Fill cells" and "Slide in". Tapping one applies it to `layoutCandidates` (split) or the
selected clip (picture in picture). "Facecam…" lets the user draw a box on the preview over the webcam (prefilled
from `suggestFaceBox`), pick a corner, size and shape, or, in a tall project, "Split: face on top" with a second box
for the game. "Reset layout" puts a clip back. While a layout is chosen, show a live preview of the cells over the
viewer.

## Find highlights (Core: Highlights.swift; engine: Analysis/HighlightAnalysis.swift, EditorModel+Highlights.swift)

Finds the best moments of a long gameplay recording on the device, with no cloud service: every second of the file
gets a score from several cues, and the best stretches become highlights. They can be marked on the timeline, made
into subclips in a "Highlights" bin, or put in order in a new sequence (a first cut of a montage), each one undo
step.

```swift
// Core
enum HighlightCue { action, intensity, voice, keywords, motion, region; var title }   // "Action", "Voice", "Words", "On screen"…
struct HighlightKeywords { phrases: [String: Double]; stretchedWordWeight: Double = 0.5
    static let standard                    // en, nl/Flemish, fr, de, es, pt, it: "let's go", "oh my god", "clutch", "ace", "kom op"…
    static func tokens(_ text) -> [String] // lower case, no accents/apostrophes, "gooooo" → "go"
    func hits(in words: [TranscriptWord]) -> [HighlightKeywordHit] }   // longest phrase wins; held letters ("noooo") are a hint
struct HighlightAudioAnalyzer { init(sampleRate:tracksPitch:); add(_ samples); finish() -> HighlightAudioFeatures }  // streaming
struct HighlightAudioFeatures { loudness, transients, bursts, pitch, voiced: [Float] /* per second */ }
struct HighlightRegion { x, y, width, height /* 0…1 from top left */; static topRightFeed, topLeftFeed; clamped
    pixelBounds(width:height:); static detail(_ luma, width:); static difference(_:_:) }
struct HighlightVideoAccumulator { add(time:histogram:region:regionWidth:); finish(seconds:) -> HighlightVideoFeatures }
struct HighlightVideoFeatures { motion, region: [Float]; init(scenes: SceneSignal, seconds:) }   // motion from scene detection's reading
struct HighlightSignals: Codable { mediaID, duration, audio, voice, voiceStream: Int?, video, region; var seconds }
struct HighlightWeights { action 1, intensity 0.6, voice 1, keywords 1.2, motion 0.4, region 1; subscript(cue) }
enum HighlightScorer { static func score(_ signals, keywordHits:, weights:) -> HighlightScores; static let strongestShare = 0.5 }
struct HighlightScores { seconds: [Double] /* 0…1 */; parts: [HighlightCue: [Double]]; keywordHits }
struct HighlightSettings { padBefore 3 s, padAfter 2 s, minLength 4 s, maxLength 30 s, mergeGap 3 s, maxCount: Int? = 10,
                           threshold: Double? = nil /* auto */; clamped; static standard }
struct Highlight: Codable { range: TimeRange /* media time */, peak: Time, score: Double, cues: [HighlightCue], keywords: [String]; summary }
enum HighlightFinder { static func find(_ scores, duration:, settings:, within: TimeRange?, frameRate:) -> [Highlight]
                       static func automaticThreshold(_ scores) -> Double }
enum HighlightError { noHighlights, notOnTimeline }
extension Project {
    mutating func addHighlightMarkers(_ highlights, mediaID:, clipIDs: Set<UUID>? = nil, color: .red) throws -> [Marker]  // "Highlight 1"…
    mutating func makeHighlightSubclips(_ highlights, mediaID:, binName: "Highlights", addedAt:) throws -> (bin: UUID?, subclips: [UUID])
    mutating func assembleHighlights(_ highlights, mediaID:, name: String? = nil, crossfade: Time = .zero) throws -> UUID   // new sequence
}

// EditorModel
struct HighlightOptions { settings, weights, keywords, region: HighlightRegion?, voiceStream: Int?, readPicture: Bool }
model.findHighlights(inMedia: mediaID, options:, within: TimeRange? = nil) async -> [Highlight]?   // reads once, then picks
model.findHighlights(inClip: clipID?, options:) async -> [Highlight]?      // the part of the file the clip plays
model.highlights(inMedia:, options:, within:) -> [Highlight]?              // instant, once read (sliders); nil: not read
model.highlightScores(inMedia:, options:) -> HighlightScores?              // per-second curve and each cue's part
model.soundStreamCount(of: mediaID) async -> Int                          // for a voice stream picker
model.addHighlightMarkers(_ highlights, mediaID:, clipID: UUID? = nil) -> Bool                 // "Add highlight markers"
model.makeHighlightSubclips(_ highlights, mediaID:) -> (bin: UUID?, subclips: [UUID])?        // "Make highlight subclips"
model.assembleHighlights(_ highlights, mediaID:, name:, crossfade: 0.5 s, open: false) -> UUID? // "Assemble highlights"
model.markHighlights(inClip:) / makeHighlightSubclips(ofMedia:) / assembleHighlights(ofMedia:)  // find + use, for the actions
model.highlightProgress   // phase (.sound "Listening for action", .voice, .picture), fraction, mediaID; model.cancelHighlights()
```

- The cues, each per second of the file and scaled against the recording itself (its median is 0, its 98th
  percentile 1, with a minimum spread so a quiet file's noise doesn't become a highlight):
  - action: sudden rises in loudness (25 ms blocks, dB above the quieter part of the 200 ms before: gunfire, hits,
    explosions) and how many such shots come in three seconds (a burst of fire);
  - intensity: the level over five seconds;
  - voice: the player's voice louder (2 dB, full at 10 dB) and higher (a semitone, full at 6) than their own usual
    voice (its median over the seconds they speak), weighted by how much of the second is voiced: shouting and
    laughing. Pitch by normalised autocorrelation, 75–500 Hz;
  - keywords: excited words in the file's transcript, when it has one (transcribe first for this cue);
  - motion: the change between frames (colour histograms, as scene detection);
  - region: new detail (text, icons) appearing in a chosen part of the picture, such as the kill feed.
  The score is half the weighted mean of the cues and half the strongest weighted cue, so a moment only one cue
  shows (only the kill feed, only a shout) still counts and moments where several agree count more; then each
  second is smoothed with its neighbours.
- Picking: peaks above the threshold (auto: the scores' mean plus 1.5 standard deviations, 0.25…0.8), best first;
  each runs from where its score falls under half its peak, padded (3 s before, 2 s after); a peak within
  `mergeGap` of a better one joins it while the two fit in `maxLength`, else it is dropped; then lengthened to
  `minLength` or cut to `maxLength` around the peak; never overlapping, on frames, at most `maxCount`, in time order.
- Reading (engine): the sound is streamed through the analyzer, never held whole (an hour costs a few seconds and
  little memory). A file with several sound streams (OBS, ShadowPlay with the microphone separate): the first is
  the game, the last (or `voiceStream`) the voice; with one stream the voice is listened for in it. The picture is
  only read when a region is watched (or `readPicture`): every frame is decoded, but only 8 a second are made small
  (256 pixels with a region, 64 without), so it takes about as long as scene detection. A file already read for
  scene detection gives its motion for nothing. What was read is saved per file
  (`Analysis/highlights-<media id>.json`): changing the settings, weights or keywords, or transcribing the file
  afterwards, picks again at once with `highlights(inMedia:options:)`.
- Markers go where each highlight starts in every clip that plays part of it (at the first frame it shows; linked
  picture and sound give one), named "Highlight 1"… in red; a frame that has a marker gets none. Subclips are
  "Highlight 1"… in a new bin "Highlights" ("Highlights 2" beside one) next to the recording. The sequence
  ("<media> highlights") has each highlight placed as the file is placed (picture with its sound linked), back to
  back, with a cross dissolve of `crossfade` on picture and sound between them; the main timeline doesn't change.
- Actions: `markers.addHighlightMarkers` (clip), `media.highlightSubclips` and `sequence.assembleHighlights` (media;
  the selected clip's when left out), all background, with the standard options.

Suggested interface (ChatGPT's side): "Find Highlights…" in the clip's menu, the Project panel's item menu and the
source viewer opens a compact sheet: a "Watch the kill feed" switch with a box to drag over the preview (prefilled
`topRightFeed`, or `topLeftFeed`), a voice stream picker when `soundStreamCount` is above one ("Mic: stream 2"),
and a Find button with the bar from `model.highlightProgress` (its phase title) and Cancel. Then the results: a
score curve under the source viewer (`highlightScores(inMedia:).seconds`) with the highlights as bands, and a list
of them (thumbnail at `peak`, length, `summary`, a checkbox each), with sliders for "How many" (`maxCount`),
"Sensitivity" (`threshold`) and "Before / After" padding that re-pick instantly with `highlights(inMedia:options:)`,
and an "Advanced" disclosure with the cue weights. Three buttons act on the checked ones: "Add markers", "Make
subclips" and "Make a montage" (`assembleHighlights(…, open: true)`, with a crossfade switch). If the file has no
transcript, a hint "Transcribe it to also catch excited words" with a Transcribe button.

## Actions and shortcuts (Core: Actions.swift, ActionList.swift, KeyShortcuts.swift; engine: EditorActions.swift, EditorModel+Actions.swift, ShortcutSettings.swift)

Every editing command is an action with a stable id. Menus, hardware-keyboard shortcuts, Pencil and trackpad
gestures, a command palette and (later) the auto-edit assistant (docs/later-ideas.md) all run them the same way, so
a command behaves the same wherever it is started. Ids never change; a changed meaning gets a new id.

```swift
// Core (Foundation only)
public struct ActionSpec { id, title, category: ActionCategory, symbol /* SF Symbol */, summary,
                           shortcut: KeyShortcut?, parameter: ActionParameter?, effect: ActionEffect }
public static let ActionSpec.all: [ActionSpec]          // menu order; ActionSpec.find(id)
public enum ActionEffect { case edit /* one undo step */, navigation, background /* analysis, then one undo step */, interface }
public enum ActionArgument { case number(Double), integer(Int), text(String), choice(String), time(Time), flag(Bool), id(UUID) }
public struct ActionParameter { name, kind /* number integer text choice time flag clip media track marker */,
                                summary, minimum, maximum, choices, defaultValue, required }
public struct KeyShortcut { key /* "k", "=", or a NamedKey raw value: "leftArrow" */, modifiers: KeyModifiers; display /* "⇧⌘Z" */ }
public struct ShortcutMap   // defaults + the user's changes; shortcut(for:), action(for:), conflicts, set(_:for:replacing:), reset, resetAll
public struct ActionCatalog // ActionCatalog.standard.json(): every action and its argument, JSON-Schema-like

// App (EditorModel)
model.actions: [EditorAction]                     // EditorAction: id, title, category, symbol, defaultShortcut,
model.actionsByCategory                           //   isEnabled(model, argument:), perform(model, argument:)
model.canPerform(actionID:argument:) -> Bool      // for greying out
model.perform(actionID:argument:) -> Bool         // false (nothing changed) when not possible now
model.performAndWait(actionID:argument:) async -> Bool   // waits for background work
model.searchActions(_ query) -> [EditorAction]    // command palette
model.interfaceRequests: AnyPublisher<EditorInterfaceRequest, Never>   // .interface actions: the screens act
model.shortcut(for:), model.setShortcut(_:for:replacing:) throws -> [String], resetShortcut(for:), resetShortcuts()
model.shortcuts: ShortcutSettings                 // ObservableObject; saved in UserDefaults ("editorShortcuts")
model.action(forKey:modifiers:), model.action(for: UIKey), model.handleKeyPress(_ UIKey) -> Bool
model.keyCommands(action: Selector) -> [UIKeyCommand], model.perform(keyCommand:)
EditorAction.catalog                              // = ActionCatalog.standard
```

- An action acts on the selected clip and the playhead unless its parameter names a clip (`clip`), media item,
  marker or track. A parameter with a default can be left out; a `required` one can't (the action is then not
  possible). Arguments outside the parameter's range or choices are refused.
- `perform` returns false and changes nothing when the action isn't possible now (no selection, nothing under the
  playhead…), so a key press can be passed on. Background actions (stabilise, blur faces, auto reframe, captions,
  auto colour, normalise, transcribe, remove fillers, voice-over) return true when the work starts; the edit lands
  as one undo step when it ends, with `model.message` saying why if it couldn't.
- `.interface` actions (export, import, zoom, command palette, shortcuts editor) change nothing in the engine: they
  ask the screens through `model.interfaceRequests` (`actionID`, `argument`).
- Shortcuts: `setShortcut` throws `ShortcutError.conflict(ids)` when other actions have the key; ask the user and
  set again with `replacing: true` (the others lose it, their ids come back). `.reserved` for keys iPadOS keeps
  (⌘H, ⌘Tab, ⌘Space, ⇧⌘3/4/5, ⌥⌘D, ⌘Q). Only changes from the defaults are saved, so a new default reaches users
  who didn't change that action. "+" is Shift and the "=" key, a capital letter is Shift and the letter.

### The ids and default shortcuts (Premiere-like)

- File: `file.export` ⌘E, `file.import` ⌘I, `file.save` ⌘S.
- Media: `media.paste` ⌘V (pasted pictures, GIFs, videos and sound; "Paste and drop media"), `media.replaceEverywhere`
  (argument: the media item to use instead of the selected clip's media).

- Media: `media.paste` ⌘V (copied clips, else pasted pictures, GIFs, videos and sound; "Paste and drop media"),
  `media.highlightSubclips` (background; media: "Find highlights").
- Edit: `edit.undo` ⌘Z, `edit.redo` ⇧⌘Z, `edit.split` ⌘K (the selected clip, else everything under the playhead),
  `edit.razor` C (every track at the playhead), `edit.delete` ⌫, `edit.rippleDelete` ⇧⌫, `edit.lift` ;,
  `edit.extract` ', `edit.insert` , and `edit.overwrite` . (argument: the media item), `edit.selectClipAtPlayhead` D,
  `edit.deselect` ⇧⌘A, `edit.selectAll` ⌘A, `edit.copy` ⌘C, `edit.cut` ⌘X, `edit.paste` (clips only, no key),
  `edit.pasteInsert` ⇧⌘V, `edit.pasteAttributes` ⌥⌘V and `edit.removeAttributes` (text: "motion, effects", "all"),
  `edit.duplicate` ⇧⌘D (⌘D stays the default transition, as Premiere), `edit.group` ⌘G, `edit.ungroup` ⇧⌘G.
- Trim: `trim.rippleStartToPlayhead` Q, `trim.rippleEndToPlayhead` W, `trim.rollLeft` ⌥←, `trim.rollRight` ⌥→,
  `trim.slipLeft` ⌥, , `trim.slipRight` ⌥. , `trim.slideLeft` ⌥⇧, , `trim.slideRight` ⌥⇧. (argument: frames, 1).
- Marks: `marks.in` I, `marks.out` O, `marks.clip` X, `marks.clearIn` ⌥I, `marks.clearOut` ⌥O, `marks.clear` ⌥X,
  `marks.goToIn` ⇧I, `marks.goToOut` ⇧O.
- Playback: `playback.playPause` Space, `playback.shuttleBackward` J, `playback.stop` K, `playback.shuttleForward` L,
  `playback.stepBackward` ←, `playback.stepForward` → (argument: frames), `playback.stepBackward5` ⇧←,
  `playback.stepForward5` ⇧→, `playback.previousEdit` ↑, `playback.nextEdit` ↓, `playback.goToStart` Home,
  `playback.goToEnd` End, `playback.goToTime` (argument: time).
- Markers: `markers.add` M (argument: name), `markers.next` ⇧M, `markers.previous` ⇧⌘M, `markers.remove` ⌥M (the
  marker at the playhead, or the one given), `markers.addSceneMarkers` (background; clip), `markers.addHighlightMarkers`
  (background; clip: "Find highlights").
- Clip: `clip.unlink` ⌘L, `clip.freezeFrame` (seconds, 2), `clip.stabilize`, `clip.removeStabilization`,
  `clip.blurFaces`, `clip.autoReframe`, `clip.resetColor`, `clip.fit.fit` / `.fill` / `.stretch` / `.original`,
  `clip.sceneEditDetection` (background; clip), `clip.replaceWithMedia` (media, required), `clip.resetLayout`,
  `clip.layout.<SplitLayout>` (`sideBySide`, `stacked`, `threeColumns`, `threeRows`, `oneAndTwo`, `grid`: the clips
  under the playhead), `clip.pip.<LayoutCorner>` (`topLeft`, `topRight`, `bottomLeft`, `bottomRight`).
- Speed: `speed.set` (speed, required), `speed.normal`, `speed.half`, `speed.double`, `speed.reverse` (flag; switches
  when left out), `speed.clearRamp`, `speed.ramp.<SpeedRampPreset>` (`rampUp`, `rampDown`, `speedUpMiddle`,
  `slowMoHit`).
- Effects: `effects.preset.<EffectPreset.id>` (`hitShake`, `glitchHit`, `velocityPunch`, `flashHit`, `beatPulse`,
  `cinematicBars`, `vhsTape`, `fisheyeCam`, `neonCutout`, and the gaming pack: `hitFlashShake`, `slowMoPunch`,
  `slowMoCinematic`, `cinematicLook`, `retroVhsGlitch`, `glitchTransition`, `headshotPop`, `dreamGlow`,
  `invertFlash`, `warpSpeed`, `dizzyCam`, `bodycam`, `retroArcade`, `posterPop`, `beatFlash`, `mirrorSplit`,
  `kaleidoTrip`, `dashBlur`, `replayLook`, `heartbeat`, `powerUp`, `rgbWobble`, `screenTear`).
- Transitions: `transitions.default` ⌘D (a one-second cross dissolve), `transitions.remove`,
  `transitions.<TransitionKind>` (seconds, 1), e.g. `transitions.crossDissolve`, `transitions.whipPanLeft`.
- Titles and captions: `text.addTitle` ⌘T (text), `text.captions`, `text.captionsFromTranscript`,
  `text.captionMode` (choice), `text.bleepMarkers`.
- Colour: `color.auto`, `color.resetGrade`.
- Audio: `audio.normalizeClip`, `audio.normalizeMix` (lufs, −14), `audio.voiceOver` ⇧⌘R (start, or stop and place),
  `audio.detectBeats`, `audio.snapToBeats`, `audio.beatMarkers`, `audio.cutToBeats`, `audio.splitAtBeats` (beats, 1),
  `audio.syncBySound` (clip), `audio.removeSilences` (threshold, −40).
- Tracks: `tracks.addVideo`, `tracks.addAudio`.
- Sequence: `sequence.nest`, `sequence.unnest`, `sequence.open`, `sequence.close`, `sequence.adjustmentLayer`,
  `sequence.assembleHighlights` (background; media).
- Transcript: `transcript.transcribe`, `transcript.removeFillers`.
- View (interface): `view.zoomIn` =, `view.zoomOut` -, `view.zoomToFit` \, `view.commandPalette` ⇧⌘P,
  `view.shortcuts` ⌥⌘K.

There are no tool modes (select, razor, slip… as in Premiere's V, C, Y) in the timeline yet; if the screens add
them, ask for `tool.*` actions.

### Suggested interface (ChatGPT's side)

- **Keyboard:** the editor's root view controller (or a `UIHostingController` subclass) returns
  `model.keyCommands(action: #selector(runKeyCommand(_:)))` from `keyCommands` and calls
  `model.perform(keyCommand:)` in `runKeyCommand`; rebuild them when `model.shortcuts` changes. As an alternative,
  `pressesBegan` calls `model.handleKeyPress(press.key)` and passes the press on when it returns false. Leave both
  out while a text field is first responder (titles, marker names, search).
- **⌘-hold overlay:** iPadOS shows the key commands' titles by itself when ⌘ is held (the commands carry the
  action's title and symbol); disabled ones are greyed.
- **Command palette (⇧⌘P, or a toolbar button):** a search field over `model.searchActions(query)`, each row with
  the symbol, title, `model.shortcut(for:)?.display` and the category; not-possible ones greyed
  (`action.isEnabled(model)`). Actions with a required parameter open a small prompt for it.
- **Menus:** `model.actionsByCategory` gives the menu bar on iPad (`UIMenuBuilder`) and the timeline's context menus.
- **Settings → Shortcuts:** the actions by category, each with its shortcut; tap to record a key (`KeyShortcut(press:)`
  from `pressesBegan`), `setShortcut`; on `.conflict(ids)` ask "⌘D is used by Apply Default Transition. Replace?"
  and set again with `replacing: true`; a reset per row and "Restore defaults" (`resetShortcuts()`); mark
  `model.shortcuts.conflicts`.
- **Pencil and trackpad:** gestures run actions too, e.g. Pencil double-tap → `edit.split`, squeeze → the command
  palette, two-finger swipe → `playback.previousEdit` / `nextEdit`.
- **Interface requests:** `.onReceive(model.interfaceRequests)` opens the export sheet, the importer, the palette or
  the shortcuts editor, and zooms the timeline.

## Project panel: bins, labels, subclips, search (Core: Bins.swift, BinSearch.swift; engine: EditorModel+Bins.swift, MediaDetailsReader.swift)

A Premiere-style Project panel for organising media. Nothing here changes what plays: clips never point at a bin,
a label or a subclip.

**Model.** `Project.panel` (`ProjectPanel`) holds `bins` (`Bin`: id, name, `parent` bin or nil for the top,
`label`), `smartBins` (`SmartBin`: a saved `MediaFilter` and `MediaSort`, shown inside `parent`), `subclips`
(`Subclip`: `mediaID`, `name`, `range` in the media's own time) and `entries` (`PanelEntry` per item: `bin`,
`label`, `rating` 0…5, `flag` `.none/.favorite/.reject`, `notes`, `details`). An *item* is a media item (file,
title, adjustment layer, nested or multicam sequence) or a subclip, named by its id. The panel is saved under
`"panel"` only once something is in it; older projects open with everything at the top. `MediaDetails`: `added`
(date the file came into the project), `created` (date taken, from the file), `videoCodec`, `audioCodec`.

**Reading** (all on the whole project, every timeline, whichever sequence is open):
- `model.panel` — bins, smart bins, subclips, entries.
- `model.binContents(bin, sortedBy:)` → `BinContents { bins, smartBins, items: [PanelItem] }` (nil: the top).
- `model.searchMedia(filter, sortedBy:)` → `[PanelItem]`; `model.smartBinItems(id)`; `model.panelItem(id)`.
- `PanelItem`: `id`, `mediaID`, `isSubclip`, `name`, `kind`, `category` (`MediaCategory`: video, audio, picture,
  gif, graphic, adjustment, sequence; `.title` for the name), `duration`, `sourceRange` (where a source viewer opens),
  `width`, `height`, `frameRate`, `hasAudio`, `bin`, `label` (`MediaLabel`, Premiere's 16, `.rgb`), `rating`, `flag`,
  `notes`, `details`, `usageCount`, `order`.
- `MediaFilter`: `text` (all words, any case and accents, in name, notes, codecs, kind), `categories`,
  `minDuration`/`maxDuration`, `minShortSide`/`maxShortSide` (720, 1080, 2160…), `shape` (landscape/portrait/square),
  `minFrameRate`/`maxFrameRate`, `usage` (`.any/.used/.unused`), `labels`, `minRating`, `flags`, `scope`
  (`.everywhere`, `.inside(bin or nil)`, `.under(bin)`), `includeSubclips`. `MediaFilter.all` matches everything.
- `MediaSort(key, ascending:)`, keys: name (numbers as numbers), dateAdded, created, duration, kind, usage, rating,
  label, resolution, frameRate. Ties go by name, then add order.
- `model.whereUsed(id)` → `[MediaPlacement]` (`sequenceID` nil for the main timeline, `trackID`, `trackName`,
  `trackKind`, `clipID`, `range`, `sourceRange`); `model.usageCount(id)` (a picture and its linked sound count
  once); `model.timelineName(of:)`; `model.reveal(use)` opens that timeline, selects the clip and moves the playhead.
- `model.binPath(bin)` for a path bar.

**Changing** (one undo step each; false and `model.message` when refused):
- Bins: `addBin(name:in:)` → id ("Bin", "Bin 2"… for an empty name), `renamePanelItem(id, to:)` (bins, smart bins,
  subclips, media items; a sequence's timeline too), `moveToBin([ids], bin)` (items, bins and smart bins; nil: the
  top; a bin can't go inside itself), `removeBin(id)` (contents go to its parent).
- `setLabel(label?, of: [ids])` (items and bins), `setRating(0…5, of:)`, `setFlag(.favorite/.reject/.none, of:)`,
  `setNotes(text, of:)` (wrap typing in `beginDrag()` / `endDrag("Notes")`).
- Subclips: `makeSubclip(of: id, range:, name:, in:)` → id (range nil: the source marks, else all; of a subclip: a
  part inside it; on the project's frames, inside the media); `makeSubclips(of:ranges:names:inNewBin:)` makes many
  at once, optionally in a new bin (for scene detection or a shot list); `setSubclipRange(id, range)`. Clips placed
  from a subclip don't follow later changes to it.
- Smart bins: `addSmartBin(name:filter:sort:in:)`, `updateSmartBin(id, filter:sort:)`; delete with `removeFromProject`.
- `removeFromProject([ids])`: subclips, smart bins, bins, and media no timeline uses (with its subclips; the files
  go when the project closes). Used media is refused ("It's used on a timeline").
- Placing: `placeItem(id, at:track:mode:)` puts a media item or subclip on the timeline being edited (a subclip
  plays its range, with its sound linked); `sourceEditItem(id, marks:, mode:, videoTrack:, audioTrack:, fitToFill:)`
  is the three-point edit (`marks` narrow a subclip in the source viewer).
- File details are read by the engine after opening and importing (`fillMediaDetails()`, no undo step).

**For tools that make bins or subclips themselves** (scene detection): Core `Project.makeSubclips(of:ranges:names:
inNewBin:addedAt:)` (ranges in the media's time; ranges under a frame are skipped) inside an `edit`/`editProject`,
or `model.makeSubclips(...)`.

### Suggested interface (ChatGPT's side)

- **Panel:** a list/grid toggle. List columns: label swatch, name, kind icon (`category`), duration, resolution,
  frame rate, usage count, rating stars, date added, codec. Grid: thumbnails (a subclip: its media's frame at
  `sourceRange.start`) with a duration badge and usage dot. A path bar (`binPath`) and a back button; bins and smart
  bins first (smart bin with a gear icon).
- **Search field** at the top (`MediaFilter.text`, scope `.under(current bin)` or `.everywhere` with a toggle) and a
  filter menu: kind chips, used/unused, label swatches, minimum stars, favourites only / hide rejects, length,
  resolution (HD, 4K, portrait), frame rate. "Save as smart bin" from the filter menu.
- **Sort menu** with the `MediaSortKey.title`s and ascending/descending.
- **Context menu / swipe actions** on an item: Rename, Label ▸ (16 swatches, None), Rating ▸, Favourite, Reject,
  Notes…, Make subclip (from the source viewer's marks), Move to bin ▸, Reveal uses ▸ (`whereUsed`, each row
  "Main · V1 · 00:00:12:03", tapping calls `reveal`), Delete (`removeFromProject`). On a bin: New bin inside,
  Rename, Label, Delete.
- **Drag and drop:** items and bins onto a bin row (`moveToBin`), onto the timeline (`placeItem` with the drop's
  time and track); multi-select with Edit mode or ⌘/⇧-click on iPad.
- **Source viewer:** opens a subclip at its `sourceRange`, its marks passed as `marks` to `sourceEditItem`.

## Speaker detection and microphone selection

In Auto captions, choose **Detect speakers**. For recordings with multiple sound tracks and no saved words,
**Microphones** lets you select one or more tracks per file. Automatic prefers named voice tracks, then mono
tracks alongside stereo, then the whole mix. A mic on its own track gives the detector better evidence than
a single mix. A shared mic, similar voices and people speaking together can still lead to wrong or missing
labels. Review the unlabelled passages in **Layout → Transcript → Speakers** before exporting.

`EditorModel.detectTimelineSpeakers(locale:microphones:)` takes a media UUID to zero-based stream set map.
Omit a file for Automatic. The app verifies the selected tracks and uses them for both recognition and
voice analysis. Speaker recognition runs on device. It uses short-lived acoustic readings, without saving
voiceprints. An existing transcript keeps its corrected words and source tracks. If no voice can be
distinguished, newly recognized words remain available for review without generating a caption track.
Correcting a selection across recordings checks all affected files before publishing the changes.
A number assigned in two recordings cannot seed new labels, even if one recording is outside the edit.
For separate microphones the detector compares peak and average power. When a quiet second input
rises and falls independently of the louder voice, the detector can leave that word unlabelled.
See [recorded digit checks](../App/Tools/SpeakerEvaluation/README.md) and
[meeting checks](../App/Tools/MeetingEvaluation/README.md) for the limits of these estimates.

The optional keys `sourceAudioStreams` and `microphoneChoiceConfirmed` in the transcript JSON record the
recognition route and whether the editor explicitly chose it. Older transcripts use Automatic. Preserve
these keys when editing text or names. A replacement recording requires a fresh transcript.

## Auto censor

Open **Transcript → Auto censor** or run `audio.autoCensor`. Transcribe first. Review the timeline or selected
sound clip, audition hits, and choose Bleep, Mute, Reverse, Project sound or Skip per word. Enter additional words and exceptions separated
by commas. The pitch in Hz and linear level control bleeps. Level also controls sampled sounds. Mask keeps the first letter. Hide replaces every
letter with a star. Only matching timed captions are updated.

`Project.censorHits(_:cleanup:clipID:sourceStreams:)` uses the transcript mapping and caption dictionaries.
Pass the same confirmed stream map to `censorStreams`, `previousCensors` and `autoCensor`. A confirmed route
limits edits to the chosen tracks that the clip plays. An empty, repeated or out-of-range index list skips
the entire route. Without confirmation, multi-stream files use likely voice tracks and skip uncertain layouts.
`EditorModel.autoCensor(_:cleanup:pitch:level:blur:custom:removing:reviewed:reviewedFiles:sourceStreams:)`
commits the reviewed changes together. Each optional `Clip.censors` entry stores a source range in flicks, stream
index, sound (bleep, mute, reverse or custom), pitch and level. The audio tap fades over 3 ms at each edge before clip effects.
Mouth blur requires one visible face and linked picture. Vision outer-lip landmarks drive standard tracked blur
masks, gated by source time. An ambiguous face or missing path stops the edit. Review the result before sharing,
especially after stream changes or when several microphones are recorded.

On iOS, a forward frame owns its start time and a reversed frame owns its end time. Auto censor uses hold
keys offset by one flick for reversed footage. When you switch direction or freeze a reversed picture,
the editor rebuilds those keys in the same undo step if it can verify the scan, original recording,
stabilization and unchanged mask. The keys persist as ordinary mask edits. The scan history stays in memory
for the current editor only, limited to 128 scans and 4,096 sampled positions.

Wait for the reversed copy to finish before checking tracked masks. The temporary preview holds several
frames at a time. If a mask is a copy, has changed or belongs to an earlier session, check its timing
frame by frame. Select a treatment again in Auto censor and enable Blur mouth to rescan the moving clip.
A unique exact match keeps its mask ID. Otherwise, inspect for duplicate masks. Check frozen pictures
separately and adjust their masks manually.

The review refreshes when transcripts change. A correction or retranscription prompts a new review in Transcript.
Matching already-treated hits default to Skip, which preserves the existing sound. Speaker metadata changes
retain the current choices. Previous audio edits lists treatments whose source times no longer match the word
list. To move a mute, select Remove on the old interval and Mute on the new word, then Apply. The edit removes
only those previous audio treatments explicitly selected. Timed caption masks and blur are left in place.
Overlapping treatments on one stream are rejected. Locked tracks or a changed review snapshot leave the
project untouched. This keeps corrections from silently exposing censored speech.

Reverse reads the original word on the chosen stream. Project sound takes the beginning of an imported audio
item's first stream, up to the word duration. Both fit by resampling across the played interval. A replacement
is limited to 30 seconds. The optional replacement field stores base64 mono signed little-endian PCM16 at 24 kHz
in each WordCensor. It travels with the project. Reversed speech is recoverable. Use mute or bleep for privacy.
