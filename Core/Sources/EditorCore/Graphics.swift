import Foundation

// Shapes and graphics: a graphic is a title clip (media kind `.title`, no file) whose `Clip.graphic` holds shapes,
// drawn under the title's words. So everything a title has works on it as it is: moving, trimming, transform,
// opacity, keyframes, effects, masks, blend modes, and words on top (a button's label; a countdown's numbers).
//
// - Shapes are placed in the frame like a clip's transform: `x`, `y` from the centre in frame widths and heights;
//   `width` in frame widths and `height` in frame heights. The clip's own transform then moves them all together.
// - Each shape's numbers are `Animatable` (keyframes on the media's own time, as effects' settings are), keyed by
//   `GraphicParameter`. `reveal` (0…1) shows the shape from its left edge only so far: a progress bar; with
//   `revealFollowsClip` it runs from 0 to 1 over the clip by itself.
// - A `GraphicCounter` replaces the title's words with a running clock (a countdown or a count up) each frame.
// - Line and arrow go from the left to the right edge of their box, through its middle; `height` is unused there.

public enum ShapeKind: String, Codable, CaseIterable, Sendable {
    case rectangle, roundedRectangle, ellipse, line, arrow, polygon, star

    public var title: String {
        switch self {
        case .rectangle: return "Rectangle"
        case .roundedRectangle: return "Rounded rectangle"
        case .ellipse: return "Ellipse"
        case .line: return "Line"
        case .arrow: return "Arrow"
        case .polygon: return "Polygon"
        case .star: return "Star"
        }
    }

    /// Drawn as a stroke only (no fill).
    public var isOpen: Bool { self == .line || self == .arrow }
}

/// A shape's numbers that can be animated.
public enum GraphicParameter: String, Codable, CaseIterable, Sendable {
    case x, y, width, height, rotation, cornerRadius, strokeWidth, reveal, opacity

    public var title: String {
        switch self {
        case .x: return "Position X"
        case .y: return "Position Y"
        case .width: return "Width"
        case .height: return "Height"
        case .rotation: return "Rotation"
        case .cornerRadius: return "Corner radius"
        case .strokeWidth: return "Stroke width"
        case .reveal: return "Reveal"
        case .opacity: return "Opacity"
        }
    }

    public var range: ClosedRange<Double> {
        switch self {
        case .x, .y: return -2...2
        case .width, .height: return 0...4
        case .rotation: return -36_000...36_000
        // A fraction of the shorter side.
        case .cornerRadius: return 0...0.5
        // A fraction of the frame's height.
        case .strokeWidth: return 0...0.2
        case .reveal, .opacity: return 0...1
        }
    }

    public var defaultValue: Double {
        switch self {
        case .x, .y, .rotation, .cornerRadius: return 0
        case .width: return 0.3
        case .height: return 0.2
        case .strokeWidth: return 0
        case .reveal, .opacity: return 1
        }
    }

    public func clamp(_ v: Double) -> Double { v.isFinite ? min(max(v, range.lowerBound), range.upperBound) : defaultValue }
}

/// A fill that runs from one colour to the next.
public struct GraphicGradient: Hashable, Codable, Sendable {
    /// At least two, spread evenly.
    public var colors: [RGBA]
    /// The direction of a linear gradient, degrees clockwise from left-to-right.
    public var angle: Double
    /// From the centre outwards instead.
    public var radial: Bool

    public init(colors: [RGBA], angle: Double = 0, radial: Bool = false) {
        self.colors = colors; self.angle = angle; self.radial = radial
    }

    func clamped() -> GraphicGradient? {
        let c = colors.map { $0.clamped() }
        guard c.count >= 2 else { return nil }
        return GraphicGradient(colors: Array(c.prefix(8)), angle: angle.isFinite ? angle : 0, radial: radial)
    }
}

/// A soft shadow under a shape.
public struct GraphicShadow: Hashable, Codable, Sendable {
    public var color: RGBA
    /// Blur, in frame heights (0…0.2).
    public var radius: Double
    /// In frame heights (−0.2…0.2), right and down.
    public var offsetX: Double
    public var offsetY: Double

    public init(color: RGBA = RGBA(0, 0, 0, 0.5), radius: Double = 0.01, offsetX: Double = 0, offsetY: Double = 0.006) {
        self.color = color; self.radius = radius; self.offsetX = offsetX; self.offsetY = offsetY
    }

    func clamped() -> GraphicShadow {
        func c(_ v: Double, _ r: ClosedRange<Double>) -> Double { v.isFinite ? min(max(v, r.lowerBound), r.upperBound) : 0 }
        return GraphicShadow(color: color.clamped(), radius: c(radius, 0...0.2), offsetX: c(offsetX, -0.2...0.2),
                             offsetY: c(offsetY, -0.2...0.2))
    }
}

/// One shape of a graphic.
public struct GraphicShape: Identifiable, Hashable, Codable, Sendable {
    public var id: UUID
    public var kind: ShapeKind
    /// The animatable numbers, keyed by `GraphicParameter.rawValue`; a missing one is its default.
    public var parameters: [String: Animatable]
    /// Corners of a polygon, points of a star (3…24).
    public var sides: Int
    /// A star's inner points, as a share of its outer radius (0.1…0.95).
    public var innerRatio: Double
    /// nil: not filled (a line or an arrow never is).
    public var fill: RGBA?
    /// Drawn instead of `fill` when set.
    public var gradient: GraphicGradient?
    /// The outline's colour; nil: none. Its width is `strokeWidth`.
    public var stroke: RGBA?
    public var shadow: GraphicShadow?
    /// An arrow's head length, as a share of the arrow's length (0.05…0.5).
    public var arrowHead: Double
    /// `reveal` runs from 0 to 1 over the clip (a progress bar), whatever it is set to.
    public var revealFollowsClip: Bool

    public init(id: UUID = UUID(), kind: ShapeKind, x: Double = 0, y: Double = 0, width: Double = 0.3,
                height: Double = 0.2, rotation: Double = 0, cornerRadius: Double = 0, fill: RGBA? = .white,
                gradient: GraphicGradient? = nil, stroke: RGBA? = nil, strokeWidth: Double = 0,
                shadow: GraphicShadow? = nil, sides: Int = 5, innerRatio: Double = 0.45, arrowHead: Double = 0.2,
                opacity: Double = 1, reveal: Double = 1, revealFollowsClip: Bool = false) {
        self.id = id; self.kind = kind
        self.sides = sides; self.innerRatio = innerRatio
        self.fill = fill; self.gradient = gradient; self.stroke = stroke; self.shadow = shadow
        self.arrowHead = arrowHead; self.revealFollowsClip = revealFollowsClip
        var p: [String: Animatable] = [:]
        let values: [GraphicParameter: Double] = [.x: x, .y: y, .width: width, .height: height, .rotation: rotation,
                                                  .cornerRadius: cornerRadius, .strokeWidth: strokeWidth,
                                                  .reveal: reveal, .opacity: opacity]
        for (key, v) in values where v != key.defaultValue { p[key.rawValue] = Animatable(value: key.clamp(v)) }
        parameters = p
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, parameters, sides, innerRatio, fill, gradient, stroke, shadow, arrowHead, revealFollowsClip
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        // A shape kind from a newer app is drawn as a rectangle rather than refusing the project.
        kind = (try? c.decodeIfPresent(ShapeKind.self, forKey: .kind)) .flatMap { $0 } ?? .rectangle
        parameters = try c.decodeIfPresent([String: Animatable].self, forKey: .parameters) ?? [:]
        sides = try c.decodeIfPresent(Int.self, forKey: .sides) ?? 5
        innerRatio = try c.decodeIfPresent(Double.self, forKey: .innerRatio) ?? 0.45
        fill = try c.decodeIfPresent(RGBA.self, forKey: .fill)
        gradient = try c.decodeIfPresent(GraphicGradient.self, forKey: .gradient)
        stroke = try c.decodeIfPresent(RGBA.self, forKey: .stroke)
        shadow = try c.decodeIfPresent(GraphicShadow.self, forKey: .shadow)
        arrowHead = try c.decodeIfPresent(Double.self, forKey: .arrowHead) ?? 0.2
        revealFollowsClip = try c.decodeIfPresent(Bool.self, forKey: .revealFollowsClip) ?? false
    }

    /// A number at a media time (`Clip.sourceTime(at:)`), with its keyframes; its default when not set.
    public func value(_ parameter: GraphicParameter, at sourceTime: Time = .zero) -> Double {
        guard let a = parameters[parameter.rawValue] else { return parameter.defaultValue }
        return parameter.clamp(a.value(at: sourceTime))
    }

    /// Sets a number without keyframes (they are dropped).
    public mutating func set(_ parameter: GraphicParameter, _ value: Double) {
        parameters[parameter.rawValue] = Animatable(value: parameter.clamp(value))
    }

    /// Every value in range (unknown keys dropped), sides and ratios kept sensible.
    public func clamped() -> GraphicShape {
        var out = self
        var p: [String: Animatable] = [:]
        for key in GraphicParameter.allCases {
            guard var a = parameters[key.rawValue] else { continue }
            a.value = key.clamp(a.value)
            a.keyframes = a.keyframes.map { Keyframe(time: $0.time, value: key.clamp($0.value), easing: $0.easing) }
                .sorted { $0.time < $1.time }
            var unique: [Keyframe] = []
            for k in a.keyframes where unique.last?.time != k.time { unique.append(k) }
            a.keyframes = unique
            p[key.rawValue] = a
        }
        out.parameters = p
        out.sides = min(max(sides, 3), 24)
        out.innerRatio = innerRatio.isFinite ? min(max(innerRatio, 0.1), 0.95) : 0.45
        out.arrowHead = arrowHead.isFinite ? min(max(arrowHead, 0.05), 0.5) : 0.2
        out.fill = kind.isOpen ? nil : fill?.clamped()
        out.gradient = kind.isOpen ? nil : gradient?.clamped()
        out.stroke = stroke?.clamped()
        out.shadow = shadow?.clamped()
        return out
    }

    /// Where and how it is drawn at a moment, in pixels of a frame `frameWidth` × `frameHeight` (y down).
    /// `clipProgress`: how far through its clip (0…1), for `revealFollowsClip`.
    public func state(at sourceTime: Time, clipProgress: Double, frameWidth: Double, frameHeight: Double) -> ShapeState {
        let w = value(.width, at: sourceTime) * frameWidth, h = value(.height, at: sourceTime) * frameHeight
        let reveal = revealFollowsClip ? min(max(clipProgress.isFinite ? clipProgress : 0, 0), 1) : value(.reveal, at: sourceTime)
        return ShapeState(centerX: frameWidth / 2 + value(.x, at: sourceTime) * frameWidth,
                          centerY: frameHeight / 2 + value(.y, at: sourceTime) * frameHeight,
                          width: w, height: kind.isOpen ? 0 : h, rotation: value(.rotation, at: sourceTime),
                          cornerRadius: (kind == .roundedRectangle ? max(value(.cornerRadius, at: sourceTime), 0) : 0) * min(w, h),
                          strokeWidth: value(.strokeWidth, at: sourceTime) * frameHeight, reveal: reveal,
                          opacity: value(.opacity, at: sourceTime))
    }

    /// The corners of a polygon, star or arrow (and a line's two ends), around the box's centre in its own pixels
    /// (y down, before rotation). Empty for the shapes drawn as rectangles and ellipses.
    public func outline(width: Double, height: Double) -> [GraphicPoint] {
        let rx = width / 2, ry = height / 2
        switch kind {
        case .rectangle, .roundedRectangle, .ellipse:
            return []
        case .line:
            return [GraphicPoint(x: -rx, y: 0), GraphicPoint(x: rx, y: 0)]
        case .arrow:
            // The shaft, then the head's two barbs from the tip.
            let head = min(width * min(max(arrowHead, 0.05), 0.5), width)
            let spread = head * 0.6
            return [GraphicPoint(x: -rx, y: 0), GraphicPoint(x: rx, y: 0),
                    GraphicPoint(x: rx - head, y: -spread), GraphicPoint(x: rx, y: 0), GraphicPoint(x: rx - head, y: spread)]
        case .polygon, .star:
            let n = min(max(sides, 3), 24)
            let count = kind == .star ? n * 2 : n
            let inner = min(max(innerRatio, 0.1), 0.95)
            return (0..<count).map { i in
                // The first point straight up.
                let angle = -Double.pi / 2 + Double(i) * 2 * Double.pi / Double(count)
                let r = kind == .star && i % 2 == 1 ? inner : 1
                return GraphicPoint(x: cos(angle) * rx * r, y: sin(angle) * ry * r)
            }
        }
    }
}

public struct GraphicPoint: Hashable, Sendable {
    public var x: Double, y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}

/// A shape as drawn at one moment, in frame pixels (y down).
public struct ShapeState: Hashable, Sendable {
    public var centerX: Double, centerY: Double
    public var width: Double, height: Double
    /// Degrees, clockwise.
    public var rotation: Double
    public var cornerRadius: Double
    public var strokeWidth: Double
    /// 0…1: how much of it shows, from its left edge.
    public var reveal: Double
    public var opacity: Double
}

/// A running clock drawn as a graphic's words.
public struct GraphicCounter: Hashable, Codable, Sendable {
    public enum Mode: String, Codable, CaseIterable, Sendable { case countdown, countUp }
    public enum Format: String, Codable, CaseIterable, Sendable {
        /// "9"
        case seconds
        /// "1:05"
        case minutesSeconds
        /// "1:02:05"
        case hoursMinutesSeconds
    }
    public var mode: Mode
    public var format: Format
    /// Where a countdown starts (nil: the clip's length, so it ends on 0 as the clip ends) or a count up starts.
    public var from: Time?
    /// Words before and after the number ("Starting in ", "s").
    public var prefix: String
    public var suffix: String

    public init(mode: Mode = .countdown, format: Format = .minutesSeconds, from: Time? = nil, prefix: String = "",
                suffix: String = "") {
        self.mode = mode; self.format = format; self.from = from; self.prefix = prefix; self.suffix = suffix
    }

    private enum CodingKeys: String, CodingKey { case mode, format, from, prefix, suffix }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = (try? c.decodeIfPresent(Mode.self, forKey: .mode)).flatMap { $0 } ?? .countdown
        format = (try? c.decodeIfPresent(Format.self, forKey: .format)).flatMap { $0 } ?? .minutesSeconds
        from = try c.decodeIfPresent(Time.self, forKey: .from)
        prefix = try c.decodeIfPresent(String.self, forKey: .prefix) ?? ""
        suffix = try c.decodeIfPresent(String.self, forKey: .suffix) ?? ""
    }

    /// The words at a clip time (time since the clip's start). A countdown shows whole seconds left rounded up
    /// (so "10" for the whole first second of ten), and 0 at the end; a count up whole seconds gone.
    public func text(atClipTime t: Time, clipDuration: Time) -> String {
        let elapsed = max(0, t.seconds)
        let seconds: Int
        switch mode {
        case .countdown:
            let start = (from ?? clipDuration).seconds
            seconds = max(0, Int((start - elapsed - 1e-9).rounded(.up)))
        case .countUp:
            seconds = max(0, Int(((from ?? .zero).seconds + elapsed + 1e-9).rounded(.down)))
        }
        return prefix + GraphicCounter.format(seconds, format) + suffix
    }

    static func format(_ seconds: Int, _ format: Format) -> String {
        func two(_ v: Int) -> String { v < 10 ? "0\(v)" : "\(v)" }
        switch format {
        case .seconds: return "\(seconds)"
        case .minutesSeconds: return "\(seconds / 60):\(two(seconds % 60))"
        case .hoursMinutesSeconds: return "\(seconds / 3600):\(two(seconds / 60 % 60)):\(two(seconds % 60))"
        }
    }
}

/// What a graphic clip draws: its shapes, lowest first, and optionally a clock as its words.
public struct GraphicContent: Hashable, Codable, Sendable {
    public var shapes: [GraphicShape]
    public var counter: GraphicCounter?

    public init(shapes: [GraphicShape] = [], counter: GraphicCounter? = nil) {
        self.shapes = shapes; self.counter = counter
    }

    private enum CodingKeys: String, CodingKey { case shapes, counter }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        shapes = try c.decodeIfPresent([GraphicShape].self, forKey: .shapes) ?? []
        counter = try c.decodeIfPresent(GraphicCounter.self, forKey: .counter)
    }

    /// One shape, for `addGraphic(.shape(.star))`.
    public static func shape(_ kind: ShapeKind, fill: RGBA? = .white) -> GraphicContent {
        var shape = GraphicShape(kind: kind, width: kind.isOpen ? 0.3 : 0.2, height: kind.isOpen ? 0 : 0.3,
                                 cornerRadius: kind == .roundedRectangle ? 0.2 : 0, fill: kind.isOpen ? nil : fill)
        if kind.isOpen {
            shape.stroke = fill ?? .white
            shape.set(.strokeWidth, 0.01)
        }
        return GraphicContent(shapes: [shape])
    }

    public func clamped() -> GraphicContent {
        GraphicContent(shapes: shapes.prefix(64).map { $0.clamped() }, counter: counter)
    }

    /// The words to draw over the shapes at a clip time: the counter's clock, else the title's own words.
    public func words(_ title: TitleContent, atClipTime t: Time, clipDuration: Time) -> TitleContent {
        guard let counter else { return title }
        var out = title
        out.text = counter.text(atClipTime: t, clipDuration: clipDuration)
        out.words = []
        return out
    }

    /// A short name for the media list ("Star", "Graphic").
    public var name: String {
        if counter != nil { return counter?.mode == .countUp ? "Timer" : "Countdown" }
        if shapes.count == 1 { return shapes[0].kind.title }
        return "Graphic"
    }
}

public enum GraphicError: Error, Equatable {
    /// The clip isn't a graphic (or isn't a title clip that could become one).
    case notAGraphic
    case noSuchShape
}

extension Project {
    /// Whether a clip is a graphic (a title clip with shapes).
    public func isGraphic(_ clip: Clip) -> Bool { clip.graphic != nil && mediaItem(clip.mediaID)?.kind == .title }

    /// Puts a graphic on a video track (as `insertTitle` puts a title): a title clip with no words unless `title`
    /// gives some (a button's label), drawn over the shapes.
    @discardableResult
    public mutating func insertGraphic(_ content: GraphicContent, title: TitleContent? = nil, name: String? = nil,
                                       inTrack trackID: UUID, at start: Time, duration: Time = Project.stillDuration,
                                       mode: PlaceMode = .nearestFree) throws -> Clip {
        let t = try trackIndex(trackID)
        guard tracks[t].kind == .video else { throw EditError.wrongTrackKind }
        guard !tracks[t].locked else { throw EditError.trackLocked }
        let content = content.clamped()
        let words = title ?? TitleContent(text: "")
        let item = MediaItem(name: name ?? content.name, kind: .title, fileName: "", duration: .zero)
        media.append(item)
        let length = max(frame, settings.frameRate.floor(duration))
        var clip = Clip(mediaID: item.id, start: start, duration: length, title: words.clamped())
        clip.graphic = content
        return place(clip, track: t, mode: mode)
    }

    /// Changes a graphic's shapes (or turns a title clip into a graphic; nil turns it back into a plain title).
    public mutating func setGraphic(_ clipID: UUID, _ content: GraphicContent?) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard mediaItem(tracks[at.track].clips[at.clip].mediaID)?.kind == .title else { throw GraphicError.notAGraphic }
        tracks[at.track].clips[at.clip].graphic = content?.clamped()
    }

    func locatedShape(_ shapeID: UUID, in clipID: UUID) throws -> (track: Int, clip: Int, shape: Int) {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        guard let graphic = tracks[at.track].clips[at.clip].graphic else { throw GraphicError.notAGraphic }
        guard let s = graphic.shapes.firstIndex(where: { $0.id == shapeID }) else { throw GraphicError.noSuchShape }
        return (at.track, at.clip, s)
    }

    /// Without keyframes: sets the number (`time` not needed). With keyframes: sets (adds or replaces) the keyframe
    /// at `time` (timeline time, inside the clip). Kept inside the parameter's range. As `setEffectParameter`.
    public mutating func setShapeParameter(_ parameter: GraphicParameter, of shapeID: UUID, in clipID: UUID,
                                           to value: Double, at time: Time?) throws {
        let at = try locatedShape(shapeID, in: clipID)
        let clip = tracks[at.track].clips[at.clip]
        guard value.isFinite else { throw EditError.outOfRange }
        let v = parameter.clamp(value)
        var a = clip.graphic!.shapes[at.shape].parameters[parameter.rawValue] ?? Animatable(value: parameter.defaultValue)
        if a.keyframes.isEmpty {
            a.value = v
        } else {
            guard let time else { throw EditError.outOfRange }
            a.keyframes.set(at: try keyframeTime(clip, time), value: v, easing: nil,
                            tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        }
        tracks[at.track].clips[at.clip].graphic!.shapes[at.shape].parameters[parameter.rawValue] = a
    }

    /// Turns animation of a shape's number on (a first keyframe at `time` with its value now) or off (it keeps the
    /// value it has at `time`).
    public mutating func setShapeKeyframing(_ on: Bool, parameter: GraphicParameter, of shapeID: UUID, in clipID: UUID,
                                            at time: Time) throws {
        let at = try locatedShape(shapeID, in: clipID)
        let clip = tracks[at.track].clips[at.clip]
        let shape = clip.graphic!.shapes[at.shape]
        var a = shape.parameters[parameter.rawValue] ?? Animatable(value: parameter.defaultValue)
        guard on != a.isAnimated else { return }
        if on {
            a.keyframes = [Keyframe(time: try keyframeTime(clip, time), value: parameter.clamp(a.value))]
        } else {
            let t = settings.frameRate.snap(time).clamped(clip.start, clip.end)
            a.value = shape.value(parameter, at: clip.sourceTime(at: t))
            a.keyframes = []
        }
        tracks[at.track].clips[at.clip].graphic!.shapes[at.shape].parameters[parameter.rawValue] = a
    }

    /// Changes how a shape's number goes on from its keyframe at a timeline time (if there is one there).
    public mutating func setShapeKeyframeEasing(_ easing: Easing, _ parameter: GraphicParameter, of shapeID: UUID,
                                                in clipID: UUID, at time: Time) throws {
        let at = try locatedShape(shapeID, in: clipID)
        let clip = tracks[at.track].clips[at.clip]
        guard var a = clip.graphic!.shapes[at.shape].parameters[parameter.rawValue] else { return }
        let t = clip.sourceTime(at: settings.frameRate.snap(time))
        guard a.keyframes.setEasing(easing, at: t, tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        else { return }
        tracks[at.track].clips[at.clip].graphic!.shapes[at.shape].parameters[parameter.rawValue] = a
    }

    /// Removes a shape's keyframe at a timeline time, if there is one. The last one going turns animation off at
    /// its value.
    public mutating func removeShapeKeyframe(_ parameter: GraphicParameter, of shapeID: UUID, in clipID: UUID,
                                             at time: Time) throws {
        let at = try locatedShape(shapeID, in: clipID)
        let clip = tracks[at.track].clips[at.clip]
        guard var a = clip.graphic!.shapes[at.shape].parameters[parameter.rawValue] else { return }
        let t = clip.sourceTime(at: settings.frameRate.snap(time))
        let last = a.keyframes.count == 1 ? a.keyframes[0].value : nil
        a.keyframes.remove(at: t, tolerance: Clip.keyframeTolerance(frame: frame, speed: clip.keyframeSpeed))
        if a.keyframes.isEmpty, let last { a.value = last }
        tracks[at.track].clips[at.clip].graphic!.shapes[at.shape].parameters[parameter.rawValue] = a
    }

    /// What is wrong with a clip's graphic, for tests.
    public func graphicProblems() -> [String] {
        var out: [String] = []
        for track in tracks {
            for clip in track.clips {
                guard let g = clip.graphic else { continue }
                if mediaItem(clip.mediaID)?.kind != .title { out.append("shapes on a clip that isn't a title on \(track.name)") }
                if track.kind != .video { out.append("a graphic on a sound track") }
                if g != g.clamped() { out.append("graphic values out of range on \(track.name)") }
            }
        }
        return out
    }
}

extension Project {
    /// The shapes of a graphic already on the timeline, for placing its media again (as a title's words are).
    func placedGraphic(of mediaID: UUID) -> GraphicContent? {
        tracks.lazy.flatMap(\.clips).first { $0.mediaID == mediaID }?.graphic
    }
}
