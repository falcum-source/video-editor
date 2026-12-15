import Foundation

// How templates are laid out and timed, whatever the frame's shape and the template's length.
//
// - Sizes and places are worked out in "short sides": units of the frame's shorter side, from the frame's centre
//   (x right, y down), so a 0.1 high bar is as many pixels high in 16:9, 9:16 and 1:1, and letters keep their
//   size. `TemplateCanvas` turns them into the frame widths and heights shapes and transforms use.
// - `safeLeft` … `safeBottom` are the edges of the part of the frame nothing covers: in a tall frame the apps put
//   their buttons and captions over the bottom and right, so templates sit higher there.
// - Lengths of moves are scaled with the template's length (`TemplateTiming`): half to twice their own time, and
//   never more than a third of the length each way, so in and out never meet.

struct TemplateCanvas {
    /// Width / height.
    let aspect: Double
    let format: TemplateAspect

    init(aspect: Double) {
        self.aspect = aspect.isFinite && aspect > 0 ? aspect : 16.0 / 9.0
        format = TemplateAspect(ratio: self.aspect)
    }

    /// The short side in frame widths and in frame heights.
    var sw: Double { aspect >= 1 ? 1 / aspect : 1 }
    var sh: Double { aspect >= 1 ? 1 : aspect }
    /// Half the frame, in short sides.
    var halfW: Double { aspect >= 1 ? aspect / 2 : 0.5 }
    var halfH: Double { aspect >= 1 ? 0.5 : 0.5 / aspect }

    var safeLeft: Double { -halfW + (format == .portrait ? 0.07 : 0.07) }
    var safeRight: Double { halfW - (format == .portrait ? 0.07 : 0.07) }
    var safeTop: Double { -halfH + (format == .portrait ? 0.2 : 0.07) }
    var safeBottom: Double { halfH - (format == .portrait ? 0.42 : 0.08) }
    var safeWidth: Double { safeRight - safeLeft }

    /// Short sides to frame widths (x and widths) and frame heights (y, heights, letter sizes, strokes).
    func fx(_ u: Double) -> Double { u * sw }
    func fy(_ u: Double) -> Double { u * sh }

    /// A shape centred at (`cx`, `cy`), `w` × `h`, all in short sides.
    func shape(_ kind: ShapeKind, _ cx: Double, _ cy: Double, _ w: Double, _ h: Double, corner: Double = 0,
               fill: RGBA? = nil, gradient: GraphicGradient? = nil, stroke: RGBA? = nil, strokeWidth: Double = 0,
               shadow: GraphicShadow? = nil, rotation: Double = 0, sides: Int = 5, innerRatio: Double = 0.45,
               arrowHead: Double = 0.2, opacity: Double = 1) -> GraphicShape {
        GraphicShape(kind: kind, x: fx(cx), y: fy(cy), width: fx(w), height: kind.isOpen ? 0 : fy(h), rotation: rotation,
                     cornerRadius: corner, fill: kind.isOpen ? nil : fill, gradient: gradient, stroke: stroke,
                     strokeWidth: fy(strokeWidth), shadow: shadow, sides: sides, innerRatio: innerRatio,
                     arrowHead: arrowHead, opacity: opacity)
    }

    /// A line from (x1, y) to (x2, y) or (x, y1) to (x, y2): a box as long as the line, turned for upright ones.
    func line(from a: (Double, Double), to b: (Double, Double), color: RGBA, width: Double) -> GraphicShape {
        let dx = b.0 - a.0, dy = b.1 - a.1
        // The length in pixels, worked out in short sides, then turned into frame widths (lines lie along x).
        let length = (dx * dx + dy * dy).squareRoot()
        let angle = atan2(dy, dx) * 180 / Double.pi
        return GraphicShape(kind: .line, x: fx((a.0 + b.0) / 2), y: fy((a.1 + b.1) / 2), width: fx(length), height: 0,
                            rotation: angle, fill: nil, stroke: color, strokeWidth: fy(width))
    }

    func at(_ cx: Double, _ cy: Double) -> ClipTransform { ClipTransform(x: fx(cx), y: fy(cy)) }

    func shadow(_ color: RGBA = RGBA(0, 0, 0, 0.45), radius: Double = 0.012, dy: Double = 0.006) -> GraphicShadow {
        GraphicShadow(color: color, radius: fy(radius), offsetX: 0, offsetY: fy(dy))
    }

    func glow(_ color: RGBA, radius: Double = 0.02) -> GraphicShadow {
        GraphicShadow(color: color, radius: fy(radius), offsetX: 0, offsetY: 0)
    }

    // MARK: Words

    /// About how wide a line of words is at a letter size (short sides): heavy fonts run about 0.62 of their size
    /// a letter, capitals and wide signs more.
    static func textWidth(_ words: String, size: Double) -> Double {
        let lines = words.split(separator: "\n", omittingEmptySubsequences: false)
        let widest = lines.map { line -> Double in
            line.reduce(0.0) { sum, ch in
                let wide = ch.isUppercase || ch.isNumber || ch.unicodeScalars.contains { $0.properties.isEmojiPresentation }
                return sum + (ch == " " ? 0.3 : wide ? 0.72 : 0.6)
            }
        }.max() ?? 0
        return widest * size
    }

    static func lineCount(_ words: String) -> Int { max(1, words.split(separator: "\n", omittingEmptySubsequences: false).count) }

    /// The letter size, at most `size`, at which the words fit `maxWidth` (but not below a quarter of `size`).
    static func fit(_ words: String, size: Double, maxWidth: Double) -> Double {
        let w = textWidth(words, size: size)
        guard w > maxWidth, w > 0 else { return size }
        return max(size * 0.25, size * maxWidth / w)
    }

    /// The words broken into lines no wider than `maxWidth` at `size` (lines typed by hand kept).
    static func wrap(_ words: String, size: Double, maxWidth: Double) -> String {
        var out: [String] = []
        for typed in words.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = ""
            for word in typed.split(separator: " ") {
                let candidate = line.isEmpty ? String(word) : line + " " + word
                if !line.isEmpty, textWidth(candidate, size: size) > maxWidth {
                    out.append(line)
                    line = String(word)
                } else {
                    line = candidate
                }
            }
            out.append(line)
        }
        return out.joined(separator: "\n")
    }
}

/// How long a template's moves take, for its length.
struct TemplateTiming {
    /// The template's length, in seconds.
    let duration: Double
    /// How much the moves are stretched (0.5…2).
    let scale: Double

    init(duration: Time, reference: Time) {
        let d = max(duration.seconds, 0.001)
        self.duration = d
        let r = max(reference.seconds, 0.001)
        scale = min(max(d / r, 0.5), 2)
    }

    /// A move's length: its own (`seconds`) stretched, at most a third of the template's length.
    func len(_ seconds: Double) -> Double { min(seconds * scale, duration / 3) }

    /// A wait before a move, stretched, kept inside the first third.
    func delay(_ seconds: Double) -> Double { min(seconds * scale, duration / 3) }

    func title(_ inStyle: TextAnimationStyle, _ outStyle: TextOutStyle, in a: Double = 0.35,
               out b: Double = 0.25) -> TitleAnimation {
        TitleAnimation(inStyle: inStyle, outStyle: outStyle, inDuration: Time(seconds: inStyle == .none ? 0.3 : len(a)),
                       outDuration: Time(seconds: outStyle == .none ? 0.2 : len(b)))
    }
}

/// How a template's shape comes in or goes out.
enum ShapeMotion {
    case none
    /// Opacity from nothing.
    case fade
    /// Shown from its left edge (`reveal`).
    case reveal
    /// Grows from nothing in both directions, overshooting a little on the way in.
    case grow
    /// Grows from nothing in width only (a line opening from its middle).
    case stretch
    /// Grows in height only (a band opening).
    case open
    /// Moved in from this far away (short sides), fading.
    case slide(Double, Double)
    /// Grows and turns in.
    case spin
}

extension Easing {
    /// Ends past its target, then settles (CSS's "back" curve).
    static let overshoot = Easing.cubicBezier(x1: 0.34, y1: 1.56, x2: 0.64, y2: 1)
}

extension GraphicShape {
    /// Gives a shape keyframes for coming in after `delay` and going out at the end of the template.
    mutating func animate(in a: ShapeMotion, out b: ShapeMotion = .fade, delay: Double = 0, inLength: Double = 0.35,
                          outLength: Double = 0.25, timing: TemplateTiming, canvas: TemplateCanvas) {
        let d = timing.duration
        let outLen = timing.len(outLength)
        let outStart = d - outLen
        let start = min(timing.delay(delay), outStart)
        let inEnd = min(start + timing.len(inLength), outStart)
        var keys: [GraphicParameter: [Keyframe]] = [:]
        func t(_ s: Double) -> Time { Time(seconds: max(0, min(s, d))) }
        func add(_ p: GraphicParameter, _ list: [(Double, Double, Easing)]) {
            for (s, v, e) in list { keys[p, default: []].append(Keyframe(time: t(s), value: v, easing: e)) }
        }
        func motion(_ m: ShapeMotion, coming: Bool) {
            // Coming in: from `away` at `from` to the value at `to`. Going out: from the value at `from` to `away`.
            let (from, to) = coming ? (start, inEnd) : (outStart, d)
            func move(_ p: GraphicParameter, _ away: Double, _ ease: Easing) {
                let v = value(p)
                add(p, coming ? [(from, away, ease), (to, v, .linear)] : [(from, v, ease), (to, away, .linear)])
            }
            switch m {
            case .none: break
            case .fade: move(.opacity, 0, coming ? .easeOut : .easeIn)
            case .reveal: move(.reveal, 0, coming ? .easeOut : .easeIn)
            case .grow:
                move(.width, 0, coming ? .overshoot : .easeIn)
                if !kind.isOpen { move(.height, 0, coming ? .overshoot : .easeIn) }
                move(.opacity, 0, coming ? .easeOut : .easeIn)
            case .stretch: move(.width, 0, coming ? .easeOut : .easeIn)
            case .open: move(.height, 0, coming ? .easeOut : .easeIn)
            case let .slide(dx, dy):
                if dx != 0 { move(.x, value(.x) + canvas.fx(dx), coming ? .easeOut : .easeIn) }
                if dy != 0 { move(.y, value(.y) + canvas.fy(dy), coming ? .easeOut : .easeIn) }
                move(.opacity, 0, coming ? .easeOut : .easeIn)
            case .spin:
                move(.rotation, value(.rotation) + (coming ? -120 : 90), coming ? .easeOut : .easeIn)
                move(.width, 0, coming ? .overshoot : .easeIn)
                if !kind.isOpen { move(.height, 0, coming ? .overshoot : .easeIn) }
            }
        }
        motion(a, coming: true)
        motion(b, coming: false)
        for (p, list) in keys {
            var unique: [Keyframe] = []
            for k in list.sorted(by: { $0.time < $1.time }) {
                if let last = unique.last, last.time == k.time {
                    // Two moves meeting at one time (a very short template): the later move's start wins.
                    unique[unique.count - 1] = k
                } else {
                    unique.append(k)
                }
            }
            parameters[p.rawValue] = Animatable(value: value(p), keyframes: unique)
        }
    }

    /// Keyframes repeating `pattern` (seconds into each beat, value, easing) every `period` seconds from `start`
    /// to the end (at most 240 beats): a pulse.
    mutating func pulse(_ p: GraphicParameter, every period: Double, from start: Double = 0,
                        pattern: [(Double, Double, Easing)], timing: TemplateTiming) {
        guard period > 0 else { return }
        var list: [Keyframe] = []
        var beat = start
        var count = 0
        while beat < timing.duration, count < 240 {
            for (s, v, e) in pattern where beat + s <= timing.duration {
                let time = Time(seconds: beat + s)
                if list.last.map({ $0.time < time }) ?? true { list.append(Keyframe(time: time, value: v, easing: e)) }
            }
            beat += period
            count += 1
        }
        guard !list.isEmpty else { return }
        parameters[p.rawValue] = Animatable(value: value(p), keyframes: list)
    }
}
