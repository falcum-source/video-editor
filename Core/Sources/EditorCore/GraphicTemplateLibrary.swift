import Foundation

// The designs of the templates (GraphicTemplates.swift lists them). Each is drawn in short sides from the frame's
// centre and kept inside the frame's safe area (GraphicTemplateLayout.swift), so it re-lays itself out for 16:9,
// 9:16 and 1:1; boxes grow with their words and long words get smaller. All designs are original: plain shapes,
// the user's words and colours.

extension GraphicTemplate {
    /// The clips of the template for a frame of this shape (width / height) and length, lowest first. A clip's
    /// keyframes are on its own clock from 0, so they play from the clip's start; its moves in and out are
    /// stretched with `duration` (nil: `defaultDuration`, else 5 seconds).
    public func parts(_ options: TemplateOptions, aspect: Double = 16.0 / 9.0, duration: Time? = nil) -> [TemplatePart] {
        let length = duration.map { max($0, Time(seconds: 0.04)) } ?? referenceDuration
        var b = TemplateBuilder(template: self, options: options, canvas: TemplateCanvas(aspect: aspect),
                                timing: TemplateTiming(duration: length, reference: referenceDuration))
        b.build()
        return b.parts
    }
}

struct TemplateBuilder {
    let template: GraphicTemplate
    let options: TemplateOptions
    let c: TemplateCanvas
    let timing: TemplateTiming
    let accent: RGBA
    let second: RGBA
    var parts: [TemplatePart] = []

    let dark = RGBA(0.06, 0.06, 0.08, 0.85)
    let soft = RGBA(0.85, 0.85, 0.9)

    init(template: GraphicTemplate, options: TemplateOptions, canvas: TemplateCanvas, timing: TemplateTiming) {
        self.template = template; self.options = options; self.c = canvas; self.timing = timing
        accent = options.accent.clamped()
        second = (options.secondary ?? template.defaultSecondary).clamped()
    }

    // MARK: Pieces

    /// A field's words: "text" and "detail" as given; the others as given, else their default.
    func value(_ id: String) -> String {
        switch id {
        case "text": return options.text
        case "detail": return options.detail
        default: return options.fields[id] ?? template.fields.first { $0.id == id }?.defaultValue ?? ""
        }
    }

    func words(_ text: String, size: Double, color: RGBA = .white, animation: TitleAnimation = .none,
               outline: RGBA? = nil, glow: RGBA? = nil) -> TitleContent {
        // Titles are at least 1% of the frame high (`TitleContent.clamped`).
        var t = TitleContent(text: text, fontName: options.fontName, size: max(c.fy(size), 0.012), color: color,
                             animation: animation)
        if let outline { t.outline = outline; t.outlineWidth = 0.1 }
        if let glow {
            t.shadow = glow; t.shadowRadius = 0.35; t.shadowOffsetX = 0; t.shadowOffsetY = 0
        } else {
            t.shadow = RGBA(0, 0, 0, 0.45); t.shadowRadius = 0.12; t.shadowOffsetY = 0.04
        }
        return t
    }

    /// Shapes alone, laid out on the whole frame.
    mutating func shapes(_ name: String, _ list: [GraphicShape]) {
        guard !list.isEmpty else { return }
        parts.append(TemplatePart(name: name, title: words("", size: 0.05), graphic: GraphicContent(shapes: list),
                                  transform: .identity))
    }

    /// Words at (`cx`, `cy`); nothing when empty.
    mutating func text(_ field: String?, _ text: String, _ cx: Double, _ cy: Double, size: Double, color: RGBA = .white,
                       animation: TitleAnimation, outline: RGBA? = nil, glow: RGBA? = nil) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        parts.append(TemplatePart(name: text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text,
                                  title: words(text, size: size, color: color, animation: animation, outline: outline,
                                               glow: glow),
                                  graphic: nil, transform: c.at(cx, cy), field: field))
    }

    /// Shapes drawn around (`cx`, `cy`) (made around the centre, moved there by the clip) with words or a clock
    /// over them: a button and its label.
    mutating func group(_ name: String, field: String?, _ text: String, _ cx: Double, _ cy: Double, size: Double,
                        color: RGBA = .white, animation: TitleAnimation = .none, shapes list: [GraphicShape],
                        counter: GraphicCounter? = nil, outline: RGBA? = nil) {
        parts.append(TemplatePart(name: name, title: words(text, size: size, color: color, animation: animation,
                                                           outline: outline),
                                  graphic: GraphicContent(shapes: list, counter: counter), transform: c.at(cx, cy),
                                  field: field))
    }

    func w(_ text: String, _ size: Double) -> Double { TemplateCanvas.textWidth(text, size: size) }

    /// A centre for something `width` wide near `x`, moved in so it stays inside the safe area.
    func inside(_ x: Double, _ width: Double) -> Double {
        width >= c.safeWidth ? (c.safeLeft + c.safeRight) / 2 : min(max(x, c.safeLeft + width / 2), c.safeRight - width / 2)
    }
    func fit(_ text: String, _ size: Double, _ maxWidth: Double) -> Double {
        TemplateCanvas.fit(text, size: size, maxWidth: maxWidth)
    }

    func shape(_ kind: ShapeKind, _ cx: Double, _ cy: Double, _ width: Double, _ height: Double, corner: Double = 0,
               fill: RGBA? = nil, gradient: GraphicGradient? = nil, stroke: RGBA? = nil, strokeWidth: Double = 0,
               shadow: GraphicShadow? = nil, rotation: Double = 0, sides: Int = 5, innerRatio: Double = 0.45,
               opacity: Double = 1, in a: ShapeMotion = .fade, out b: ShapeMotion = .fade, delay: Double = 0,
               inLength: Double = 0.35, outLength: Double = 0.25) -> GraphicShape {
        var s = c.shape(kind, cx, cy, width, height, corner: corner, fill: fill, gradient: gradient, stroke: stroke,
                        strokeWidth: strokeWidth, shadow: shadow, rotation: rotation, sides: sides,
                        innerRatio: innerRatio, opacity: opacity)
        s.animate(in: a, out: b, delay: delay, inLength: inLength, outLength: outLength, timing: timing, canvas: c)
        return s
    }

    var slideIn: TitleAnimation { timing.title(.slideUp, .fade) }
    var fadeIn: TitleAnimation { timing.title(.fade, .fade, in: 0.25) }
    var popIn: TitleAnimation { timing.title(.pop, .fade, in: 0.3, out: 0.2) }
    var bounceIn: TitleAnimation { timing.title(.bounce, .pop, in: 0.5, out: 0.25) }

    // MARK: The designs

    mutating func build() {
        let L = c.safeLeft, R = c.safeRight, T = c.safeTop, B = c.safeBottom
        switch template {
        case .lowerThird:
            let name = value("text"), role = value("detail")
            let maxW = min(c.safeWidth, 1.2)
            let ns = fit(name, 0.055, maxW - 0.1), rs = fit(role, 0.034, maxW - 0.1)
            let bw = min(maxW, max(0.6, w(name, ns) + 0.12, w(role, rs) + 0.12)), h = 0.14
            let cx = L + bw / 2, cy = B - h / 2
            shapes("Lower third", [
                shape(.rectangle, cx, cy, bw, h, fill: dark, shadow: c.shadow(), in: .reveal, out: .reveal, inLength: 0.4),
                shape(.rectangle, L + 0.006, cy, 0.012, h, fill: accent, in: .open, out: .fade, inLength: 0.15),
            ])
            text("text", name, cx, role.isEmpty ? cy : cy - 0.025, size: ns, animation: slideIn)
            text("detail", role, cx, cy + 0.037, size: rs, color: soft, animation: slideIn)

        case .lowerThirdNeon:
            let name = value("text"), role = value("detail")
            let maxW = min(c.safeWidth, 1.2)
            let ns = fit(name, 0.055, maxW - 0.12), rs = fit(role, 0.032, maxW - 0.12)
            let bw = min(maxW, max(0.56, w(name, ns) + 0.14, w(role, rs) + 0.14)), h = 0.16
            let cx = L + bw / 2, cy = B - h / 2
            shapes("Neon lower third", [
                shape(.roundedRectangle, cx, cy, bw, h, corner: 0.35, fill: RGBA(0, 0, 0, 0.55), stroke: accent,
                      strokeWidth: 0.006, shadow: c.glow(accent.withAlpha(0.8)), in: .reveal, out: .fade, inLength: 0.45),
                shape(.rectangle, cx, cy + 0.012, bw - 0.14, 0.004, fill: second, shadow: c.glow(second, radius: 0.01),
                      in: .stretch, out: .stretch, delay: 0.2),
            ])
            text("text", name, cx, cy - 0.03, size: ns, animation: fadeIn, glow: accent)
            text("detail", role, cx, cy + 0.045, size: rs, color: second, animation: fadeIn)

        case .lowerThirdSplit:
            let name = value("text"), role = value("detail")
            let maxW = min(c.safeWidth, 1.2)
            let ns = fit(name, 0.05, maxW - 0.08), rs = fit(role, 0.03, maxW - 0.11)
            let w1 = min(maxW, w(name, ns) + 0.08), w2 = min(maxW - 0.03, w(role, rs) + 0.08)
            let h1 = 0.085, h2 = 0.06
            let y2 = B - h2 / 2, y1 = y2 - h2 / 2 - h1 / 2 + 0.005
            var list = [shape(.rectangle, L + w1 / 2, y1, w1, h1, fill: accent, shadow: c.shadow(), in: .slide(-0.3, 0))]
            if !role.isEmpty {
                list.insert(shape(.rectangle, L + 0.03 + w2 / 2, y2, w2, h2, fill: second, in: .slide(-0.3, 0),
                                  delay: 0.12), at: 0)
            }
            shapes("Split lower third", list)
            text("text", name, L + w1 / 2, y1, size: ns, animation: fadeIn)
            text("detail", role, L + 0.03 + w2 / 2, y2, size: rs, animation: timing.title(.fade, .fade, in: 0.4))

        case .lowerThirdMinimal:
            let name = value("text"), role = value("detail")
            let ns = fit(name, 0.06, c.safeWidth), rs = fit(role, 0.034, c.safeWidth)
            let nameW = w(name, ns), roleW = w(role, rs)
            shapes("Minimal lower third", [
                shape(.rectangle, L + 0.06, B - 0.135, 0.12, 0.006, fill: accent, in: .reveal, out: .reveal),
            ])
            text("text", name, L + nameW / 2, B - 0.08, size: ns, animation: slideIn)
            text("detail", role, L + roleW / 2, B - 0.025, size: rs, color: soft, animation: slideIn)

        case .lowerThirdBadge:
            let name = value("text"), handle = value("detail"), tag = value("tag")
            let ts = fit(tag, 0.032, 0.34)
            let d = max(0.14, w(tag, ts) + 0.06)
            let maxW = min(c.safeWidth - d * 0.8, 1.1)
            let ns = fit(name, 0.05, maxW - 0.1), hs = fit(handle, 0.03, maxW - 0.1)
            let bw = min(maxW, max(0.45, w(name, ns) + 0.1, w(handle, hs) + 0.1)), h = 0.12
            let cy = B - 0.07, bx = L + d * 0.8 + bw / 2
            shapes("Badge lower third", [
                shape(.rectangle, bx, cy, bw, h, fill: dark, shadow: c.shadow(), in: .reveal, out: .reveal,
                      delay: 0.15, inLength: 0.4),
            ])
            group("Badge", field: "tag", tag, L + d / 2, cy, size: ts, color: .white,
                  animation: popIn,
                  shapes: [shape(.polygon, 0, 0, d, 0.14, fill: accent, stroke: .white, strokeWidth: 0.004,
                                 shadow: c.shadow(), sides: 6, in: .spin, out: .grow)])
            text("text", name, bx, handle.isEmpty ? cy : cy - 0.022, size: ns, animation: slideIn)
            text("detail", handle, bx, cy + 0.034, size: hs, color: accent, animation: slideIn)

        case .subscribeButton:
            let label = value("text")
            let size = fit(label, 0.045, c.safeWidth - 0.1)
            let bw = max(0.3, w(label, size) + 0.1), h = 0.1
            group("Subscribe", field: "text", label, R - bw / 2, B - h / 2, size: size, animation: popIn,
                  shapes: [shape(.roundedRectangle, 0, 0, bw, h, corner: 0.5, fill: second, shadow: c.shadow(),
                                 in: .grow, out: .grow)])

        case .followReminder:
            let message = value("text"), channel = value("detail")
            let size = fit(message, 0.042, c.safeWidth - 0.16)
            let bw = w(message, size) + 0.16, h = 0.1
            let cy = B - h / 2 - (channel.isEmpty ? 0 : 0.055)
            shapes("Follow reminder", [
                shape(.roundedRectangle, 0, cy, bw, h, corner: 0.5, fill: dark, stroke: accent, strokeWidth: 0.004,
                      shadow: c.glow(accent.withAlpha(0.6)), in: .grow, out: .grow),
                shape(.star, -bw / 2 + 0.06, cy, 0.055, 0.055, fill: accent, in: .spin, out: .spin, delay: 0.15),
            ])
            text("text", message, 0.03, cy, size: size, animation: popIn)
            text("detail", channel, 0, B - 0.02, size: fit(channel, 0.032, c.safeWidth), color: accent, animation: slideIn)

        case .likeSubscribeBar:
            let items = [("text", value("text"), accent), ("detail", value("detail"), dark),
                         ("third", value("third"), RGBA(0.85, 0.05, 0.05))].filter { !$0.1.isEmpty }
            let size = 0.04, h = 0.085, gap = 0.04
            let sizes = items.map { fit($0.1, size, c.safeWidth - 0.08) }
            let widths = zip(items, sizes).map { w($0.1, $1) + 0.08 }
            let row = widths.reduce(0, +) + gap * Double(max(0, items.count - 1))
            var x = -row / 2
            for (i, item) in items.enumerated() {
                let cx: Double, cy: Double
                if row <= c.safeWidth {
                    cx = x + widths[i] / 2; cy = B - h / 2
                    x += widths[i] + gap
                } else {
                    // Too wide for a row (a tall frame): one above the other, the last lowest.
                    cx = 0; cy = B - h / 2 - Double(items.count - 1 - i) * (h + 0.025)
                }
                let delay = 0.2 * Double(i)
                group(item.1, field: item.0, item.1, cx, cy, size: sizes[i],
                      animation: TitleAnimation(inStyle: .pop, outStyle: .fade,
                                                inDuration: Time(seconds: timing.len(0.3) + timing.delay(delay)),
                                                outDuration: Time(seconds: timing.len(0.2))),
                      shapes: [shape(.roundedRectangle, 0, 0, widths[i], h, corner: 0.5, fill: item.2,
                                     stroke: .white.withAlpha(0.8), strokeWidth: 0.003, shadow: c.shadow(),
                                     in: .grow, out: .grow, delay: delay)])
            }

        case .socialHandle:
            let handle = value("text"), place = value("detail")
            let size = fit(handle, 0.04, c.safeWidth - 0.12)
            let bw = w(handle, size) + 0.12, h = 0.08
            let cx = L + bw / 2, cy = B - h / 2
            shapes("Social handle", [
                shape(.roundedRectangle, cx, cy, bw, h, corner: 0.5, fill: dark, shadow: c.shadow(), in: .reveal,
                      out: .reveal),
                shape(.ellipse, L + 0.04, cy, 0.03, 0.03, fill: accent, in: .grow, out: .fade, delay: 0.2),
            ])
            text("text", handle, cx + 0.02, cy, size: size, animation: fadeIn)
            text("detail", place, L + w(place, 0.03) / 2, cy - h / 2 - 0.03, size: fit(place, 0.03, c.safeWidth),
                 color: soft, animation: slideIn)

        case .killFeed:
            killRows([value("detail")])

        case .killFeedStack:
            killRows([value("detail"), value("second"), value("third")])

        case .scoreboard:
            let left = value("text"), right = value("detail"), round = value("round")
            let mid = 0.26, h = 0.1, cy = T + h / 2
            let teamMax = (c.safeWidth - mid) / 2
            let ls = fit(left, 0.038, teamMax - 0.05), rs = fit(right, 0.038, teamMax - 0.05)
            let tw = min(teamMax, max(0.24, w(left, ls) + 0.06, w(right, rs) + 0.06))
            let slide = ShapeMotion.slide(0, -0.12)
            shapes("Scoreboard", [
                shape(.rectangle, -(mid + tw) / 2, cy, tw, h, fill: accent, shadow: c.shadow(), in: slide, out: slide),
                shape(.rectangle, (mid + tw) / 2, cy, tw, h, fill: second, shadow: c.shadow(), in: slide, out: slide),
                shape(.rectangle, 0, cy, mid, h + 0.02, fill: dark, shadow: c.shadow(), in: slide, out: slide),
                shape(.rectangle, 0, cy, 0.025, 0.006, fill: .white, in: .fade, out: .fade, delay: 0.2),
            ])
            text("text", left, -(mid + tw) / 2, cy, size: ls, animation: fadeIn)
            text("detail", right, (mid + tw) / 2, cy, size: rs, animation: fadeIn)
            text("score1", value("score1"), -0.065, cy, size: 0.06, animation: popIn)
            text("score2", value("score2"), 0.065, cy, size: 0.06, animation: popIn)
            if !round.isEmpty {
                let size = fit(round, 0.028, c.safeWidth - 0.06)
                let rw = w(round, size) + 0.06
                group(round, field: "round", round, 0, cy + h / 2 + 0.05, size: size, color: accent, animation: fadeIn,
                      shapes: [shape(.roundedRectangle, 0, 0, rw, 0.055, corner: 0.5, fill: dark, in: .grow,
                                     out: .fade, delay: 0.25)])
            }

        case .roundBanner:
            let title = value("text"), note = value("detail")
            let h = note.isEmpty ? 0.2 : 0.26
            let full = c.halfW * 2
            shapes("Round banner", [
                shape(.rectangle, 0, 0, full, h, fill: dark, in: .open, out: .open),
                shape(.rectangle, 0, -h / 2, full, 0.008, fill: accent, in: .stretch, out: .stretch, delay: 0.1),
                shape(.rectangle, 0, h / 2, full, 0.008, fill: accent, in: .stretch, out: .stretch, delay: 0.1),
            ])
            text("text", title, 0, note.isEmpty ? 0 : -0.025, size: fit(title, 0.11, c.safeWidth), animation: popIn)
            text("detail", note, 0, 0.075, size: fit(note, 0.04, c.safeWidth), color: accent, animation: fadeIn)

        case .punchTitle:
            let word = value("text"), under = value("detail")
            let d = min(0.8, c.safeWidth)
            shapes("Burst", [
                shape(.star, 0, 0, d, d, fill: accent, sides: 12, innerRatio: 0.72, in: .spin, out: .grow),
                shape(.star, 0, 0, d * 0.78, d * 0.78, fill: second, rotation: 15, sides: 12, innerRatio: 0.72,
                      in: .spin, out: .grow, delay: 0.06),
            ])
            text("text", word, 0, 0, size: fit(word, 0.16, c.safeWidth), animation: bounceIn, outline: .black)
            text("detail", under, 0, d / 2 + 0.04, size: fit(under, 0.05, c.safeWidth), animation: fadeIn,
                 outline: .black)

        case .victoryBanner:
            let word = value("text"), score = value("detail")
            let full = c.halfW * 1.6
            shapes("Victory banner", [
                shape(.rectangle, 0, -0.01, full, 0.2, fill: accent, shadow: c.shadow(), rotation: -4,
                      in: .slide(-0.8, 0), out: .slide(0.8, 0)),
                shape(.rectangle, 0, 0.13, full * 0.8, 0.05, fill: second, rotation: -4, in: .slide(0.8, 0),
                      out: .slide(-0.8, 0), delay: 0.1),
            ])
            text("text", word, 0, -0.01, size: fit(word, 0.13, c.safeWidth), animation: popIn, outline: .black)
            text("detail", score, 0, 0.13, size: fit(score, 0.036, full * 0.7), animation: fadeIn)

        case .clipOfTheWeek:
            let banner = value("text"), by = value("detail")
            let bs = fit(banner, 0.045, c.safeWidth - 0.2), ds = fit(by, 0.032, c.safeWidth - 0.08)
            let w1 = w(banner, bs) + 0.08, h1 = 0.085, w2 = w(by, ds) + 0.08, h2 = 0.06
            let y1 = T + h1 / 2, y2 = T + h1 + 0.01 + h2 / 2
            var list = [shape(.rectangle, L + w1 / 2, y1, w1, h1, fill: accent, shadow: c.shadow(), in: .reveal,
                              out: .reveal)]
            if !by.isEmpty {
                list.append(shape(.rectangle, L + w2 / 2, y2, w2, h2, fill: dark, in: .reveal, out: .reveal, delay: 0.15))
            }
            if L + w1 + 0.1 <= R {
                list.append(shape(.star, L + w1 + 0.055, y1, 0.07, 0.07, fill: accent, shadow: c.glow(accent),
                                  in: .spin, out: .spin, delay: 0.3))
            }
            shapes("Clip of the week", list)
            text("text", banner, L + w1 / 2, y1, size: bs, color: RGBA(0.05, 0.05, 0.07), animation: fadeIn)
            text("detail", by, L + w2 / 2, y2, size: ds, animation: fadeIn)

        case .highlightTag:
            let tag = value("text")
            let size = fit(tag, 0.036, c.safeWidth - 0.1)
            let tw = w(tag, size) + 0.1, h = 0.07
            let cx = L + tw / 2, cy = T + h / 2
            shapes("Highlight tag", [
                shape(.roundedRectangle, cx, cy, tw, h, corner: 0.3, fill: accent, shadow: c.shadow(), in: .reveal,
                      out: .reveal),
                shape(.polygon, L + 0.035, cy, 0.03, 0.03, fill: .white, rotation: 90, sides: 3, in: .grow,
                      out: .fade, delay: 0.15),
            ])
            text("text", tag, cx + 0.02, cy, size: size, animation: fadeIn)

        case .playerCard:
            let name = value("text"), title = value("detail"), stats = value("stats")
            let cw = min(0.55, c.safeWidth), ch = 0.3
            let cx = L + cw / 2, cy = (T + B) / 2
            let slide = ShapeMotion.slide(-0.3, 0)
            shapes("Player card", [
                shape(.roundedRectangle, cx, cy, cw, ch, corner: 0.08, fill: dark, shadow: c.shadow(), in: slide,
                      out: slide),
                shape(.rectangle, cx, cy - ch / 2 + 0.03, cw - 0.02, 0.05, fill: accent, in: .reveal, out: .fade,
                      delay: 0.15),
            ])
            text("detail", title, cx, cy - ch / 2 + 0.03, size: fit(title, 0.032, cw - 0.06), animation: fadeIn)
            text("text", name, cx, cy - 0.01, size: fit(name, 0.06, cw - 0.06), animation: slideIn)
            text("stats", stats, cx, cy + 0.08, size: fit(stats, 0.04, cw - 0.06), color: accent, animation: slideIn)

        case .countdown:
            let d = 0.25
            group("Countdown", field: nil, "", 0, 0, size: 0.09, shapes: [
                shape(.ellipse, 0, 0, d, d, fill: dark, stroke: accent, strokeWidth: 0.008, shadow: c.shadow(),
                      in: .grow, out: .fade),
            ], counter: GraphicCounter(mode: .countdown, format: .seconds))

        case .countdown321:
            let label = value("text")
            let d = min(0.45, c.safeWidth)
            var ring = c.shape(.ellipse, 0, 0, d, d, fill: dark, stroke: accent, strokeWidth: 0.012,
                               shadow: c.glow(accent.withAlpha(0.7)))
            // A beat on every second the numbers change.
            for (p, full) in [(GraphicParameter.width, c.fx(d)), (.height, c.fy(d))] {
                ring.pulse(p, every: 1, pattern: [(0, full * 0.82, .overshoot), (0.3, full, .linear)], timing: timing)
            }
            group("Countdown", field: nil, "", 0, 0, size: 0.22, shapes: [ring],
                  counter: GraphicCounter(mode: .countdown, format: .seconds), outline: .black)
            text("text", label, 0, -d / 2 - 0.07, size: fit(label, 0.05, c.safeWidth), animation: fadeIn)

        case .countUpTimer:
            let label = value("text")
            let prefix = label.isEmpty ? "" : label + " "
            let size = 0.04
            let tw = w(prefix + "00:00", size) + 0.08, h = 0.075
            group("Timer", field: "text", "", R - tw / 2, T + h / 2, size: size, color: accent, shapes: [
                shape(.roundedRectangle, 0, 0, tw, h, corner: 0.3, fill: dark, stroke: accent.withAlpha(0.6),
                      strokeWidth: 0.003, in: .fade, out: .fade),
            ], counter: GraphicCounter(mode: .countUp, format: .minutesSeconds, prefix: prefix))

        case .progressBar:
            let full = c.halfW * 2, h = 0.012
            // Along the bottom; on a tall frame along the top, where the apps' own controls aren't.
            let y = c.format == .portrait ? -c.halfH + h / 2 : c.halfH - h / 2
            var back = c.shape(.rectangle, 0, y, full, h, fill: RGBA(1, 1, 1, 0.25))
            back.animate(in: .fade, out: .none, timing: timing, canvas: c)
            var front = c.shape(.rectangle, 0, y, full, h, fill: accent)
            front.revealFollowsClip = true
            shapes("Progress bar", [back, front])

        case .startingSoon:
            let title = value("text"), under = value("detail")
            let ts = fit(title, 0.1, c.safeWidth)
            shapes("Starting soon", [
                shape(.rectangle, 0, 0, c.halfW * 2, c.halfH * 2,
                      gradient: GraphicGradient(colors: [RGBA(0.04, 0.04, 0.07), accent.mixed(with: .black, amount: 0.7)],
                                                angle: 90),
                      in: .fade, out: .fade, inLength: 0.6, outLength: 0.6),
                shape(.rectangle, 0, 0.01, min(c.safeWidth, w(title, ts) + 0.1), 0.008, fill: accent, in: .stretch,
                      out: .stretch, delay: 0.3),
            ])
            text("text", title, 0, -0.07, size: ts, animation: timing.title(.scaleUp, .fade, in: 0.6))
            group("Time left", field: nil, "", 0, 0.1, size: 0.08, color: accent, shapes: [],
                  counter: GraphicCounter(mode: .countdown, format: .minutesSeconds))
            text("detail", under, 0, 0.2, size: fit(under, 0.036, c.safeWidth), color: soft, animation: fadeIn)

        case .liveBadge:
            let label = value("text")
            let size = fit(label, 0.038, c.safeWidth - 0.11)
            let bw = w(label, size) + 0.11, h = 0.065
            let cx = L + bw / 2, cy = T + h / 2
            var dot = c.shape(.ellipse, L + 0.035, cy, 0.022, 0.022, fill: .white)
            dot.pulse(.opacity, every: 1, pattern: [(0, 1, .easeInOut), (0.5, 0.2, .easeInOut)], timing: timing)
            shapes("Live badge", [
                shape(.roundedRectangle, cx, cy, bw, h, corner: 0.3, fill: second, shadow: c.shadow(), in: .grow,
                      out: .fade),
                dot,
            ])
            text("text", label, cx + 0.016, cy, size: size, animation: popIn)

        case .chatBubble:
            let name = value("text"), message = value("detail")
            let maxW = min(0.7, c.safeWidth - 0.1)
            let ms = 0.038
            let wrapped = TemplateCanvas.wrap(message, size: ms, maxWidth: maxW)
            let lines = Double(TemplateCanvas.lineCount(wrapped))
            let msize = fit(wrapped, ms, maxW), nsize = fit(name, 0.03, maxW)
            let mh = lines * msize * 1.25, pad = 0.025
            let bw = max(w(name, nsize), w(wrapped, msize)) + 0.08
            let bh = pad + (name.isEmpty ? 0 : 0.03 + 0.012) + mh + pad
            let cx = L + bw / 2, cy = B - 0.2 - bh / 2
            let top = cy - bh / 2
            shapes("Chat message", [
                shape(.roundedRectangle, cx, cy, bw, bh, corner: 0.25, fill: RGBA(0.12, 0.12, 0.16, 0.92),
                      stroke: accent.withAlpha(0.7), strokeWidth: 0.003, shadow: c.shadow(), in: .grow, out: .fade),
                shape(.polygon, L + 0.06, cy + bh / 2 + 0.01, 0.04, 0.03, fill: RGBA(0.12, 0.12, 0.16, 0.92),
                      rotation: 180, sides: 3, in: .fade, out: .fade, delay: 0.1),
            ])
            text("text", name, cx, top + pad + 0.015, size: nsize, color: accent, animation: fadeIn)
            text("detail", wrapped, cx, top + pad + (name.isEmpty ? 0 : 0.042) + mh / 2, size: msize,
                 animation: timing.title(.typewriter, .fade, in: 0.6))

        case .followerAlert:
            let alert = value("text"), name = value("detail")
            let asize = fit(alert, 0.035, c.safeWidth - 0.2), nsize = fit(name, 0.06, c.safeWidth - 0.2)
            let pw = min(c.safeWidth, max(w(alert, asize), w(name, nsize)) + 0.2), ph = 0.17
            let cy = T + ph / 2 + 0.02
            let slide = ShapeMotion.slide(0, -0.25)
            shapes("Follower alert", [
                shape(.roundedRectangle, 0, cy, pw, ph, corner: 0.2, fill: dark, stroke: accent, strokeWidth: 0.005,
                      shadow: c.glow(accent.withAlpha(0.6)), in: slide, out: slide),
                shape(.star, -pw / 2 + 0.05, cy, 0.05, 0.05, fill: accent, in: .spin, out: .fade, delay: 0.25),
                shape(.star, pw / 2 - 0.05, cy, 0.05, 0.05, fill: accent, in: .spin, out: .fade, delay: 0.3),
            ])
            text("text", alert, 0, cy - 0.04, size: asize, color: accent, animation: fadeIn)
            text("detail", name, 0, cy + 0.025, size: nsize, animation: bounceIn)

        case .introTitle:
            let title = value("text"), sub = value("detail")
            let ts = fit(title, 0.12, c.safeWidth)
            let lw = min(c.safeWidth, w(title, ts) + 0.2)
            shapes("Intro lines", [
                shape(.rectangle, 0, -0.1, lw, 0.006, fill: accent, in: .stretch, out: .stretch, inLength: 0.6),
                shape(.rectangle, 0, 0.08, lw, 0.006, fill: accent, in: .stretch, out: .stretch, delay: 0.1,
                      inLength: 0.6),
            ])
            text("text", title, 0, -0.01, size: ts, animation: timing.title(.scaleUp, .fade, in: 0.6, out: 0.4))
            text("detail", sub, 0, 0.14, size: fit(sub, 0.045, c.safeWidth), color: soft,
                 animation: timing.title(.fade, .fade, in: 0.8, out: 0.4))

        case .introTitleBold:
            let title = value("text"), sub = value("detail")
            let ts = fit(title, 0.13, c.safeWidth - 0.1)
            shapes("Bold intro", [
                shape(.rectangle, 0, 0, c.halfW * 2, c.halfH * 2, fill: accent, in: .reveal, out: .reveal,
                      inLength: 0.3),
                shape(.rectangle, 0, 0, min(c.safeWidth, w(title, ts) + 0.14), ts + 0.1, fill: RGBA(0.05, 0.05, 0.07),
                      rotation: -3, in: .grow, out: .grow, delay: 0.15),
            ])
            text("text", title, 0, 0, size: ts, animation: popIn)
            text("detail", sub, 0, ts / 2 + 0.1, size: fit(sub, 0.045, c.safeWidth),
                 color: RGBA(0.05, 0.05, 0.07), animation: fadeIn)

        case .chapterHeader:
            let title = value("text"), chapter = value("detail")
            let ts = fit(title, 0.08, c.safeWidth), cs = fit(chapter, 0.03, c.safeWidth - 0.06)
            let tw = w(title, ts), cw = w(chapter, cs) + 0.06
            let cy = (T + B) / 2
            var list = [shape(.rectangle, L + tw / 2, cy + ts / 2 + 0.03, tw, 0.008, fill: accent, in: .reveal,
                              out: .reveal, delay: 0.2)]
            if !chapter.isEmpty {
                list.append(shape(.roundedRectangle, L + cw / 2, cy - ts / 2 - 0.05, cw, 0.055, corner: 0.5,
                                  fill: accent, in: .reveal, out: .fade))
            }
            shapes("Chapter header", list)
            text("detail", chapter, L + cw / 2, cy - ts / 2 - 0.05, size: cs, color: RGBA(0.05, 0.05, 0.07),
                 animation: fadeIn)
            text("text", title, L + tw / 2, cy, size: ts, animation: slideIn)

        case .sectionDivider:
            let title = value("text")
            let ts = fit(title, 0.06, c.safeWidth - 0.12)
            let tw = w(title, ts)
            let line = min(0.3, (c.safeWidth - tw) / 2 - 0.06)
            var list: [GraphicShape] = []
            if line > 0.04 {
                for side in [-1.0, 1.0] {
                    list.append(shape(.rectangle, side * (tw / 2 + 0.04 + line / 2), 0, line, 0.005, fill: accent,
                                      in: .stretch, out: .stretch, inLength: 0.5))
                }
            }
            shapes("Section lines", list)
            text("text", title, 0, 0, size: ts, animation: timing.title(.scaleUp, .fade, in: 0.5))

        case .quoteCard:
            let quote = value("text"), who = value("detail")
            let pw = min(c.safeWidth, 1.0)
            let qs = 0.05
            let wrapped = TemplateCanvas.wrap(quote, size: qs, maxWidth: pw - 0.2)
            let size = fit(wrapped, qs, pw - 0.2)
            let lines = Double(TemplateCanvas.lineCount(wrapped))
            let qh = lines * size * 1.25
            let ph = min(c.halfH * 2 - 0.1, qh + 0.2 + (who.isEmpty ? 0 : 0.06))
            let top = -ph / 2
            shapes("Quote card", [
                shape(.roundedRectangle, 0, 0, pw, ph, corner: 0.06, fill: dark, shadow: c.shadow(), in: .grow,
                      out: .fade),
                shape(.rectangle, -pw / 2 + 0.008, 0, 0.016, ph - 0.06, fill: accent, in: .open, out: .fade, delay: 0.15),
            ])
            text(nil, "\u{201C}", -pw / 2 + 0.08, top + 0.07, size: 0.14, color: accent, animation: popIn)
            text("text", wrapped, 0, top + 0.1 + qh / 2, size: size, animation: timing.title(.fade, .fade, in: 0.6))
            text("detail", who.isEmpty ? "" : "\u{2014} " + who, 0, top + 0.1 + qh + 0.05,
                 size: fit(who, 0.034, pw - 0.2), color: accent, animation: fadeIn)

        case .facecamFrame, .webcamNeon, .webcamCorners, .webcamNamePlate:
            camera()

        case .endScreen:
            endScreen()

        case .arrowCallout:
            let label = value("text")
            let size = fit(label, 0.04, 0.5)
            let lw = w(label, size) + 0.08
            let from = (x: c.format == .landscape ? -0.45 : -0.2, y: -0.2), to = (x: 0.12, y: 0.05)
            let dx = to.x - from.x, dy = to.y - from.y
            let length = (dx * dx + dy * dy).squareRoot()
            var arrow = c.shape(.arrow, (from.x + to.x) / 2, (from.y + to.y) / 2, length, 0, stroke: accent,
                                strokeWidth: 0.012, shadow: c.shadow(), rotation: atan2(dy, dx) * 180 / Double.pi,
                                arrowHead: 0.25)
            arrow.animate(in: .reveal, out: .fade, delay: 0.15, inLength: 0.35, timing: timing, canvas: c)
            shapes("Arrow", [arrow])
            group(label, field: "text", label, inside(from.x - lw / 2 + 0.02, lw), from.y - 0.05, size: size,
                  animation: popIn,
                  shapes: [shape(.roundedRectangle, 0, 0, lw, 0.075, corner: 0.4, fill: accent, shadow: c.shadow(),
                                 in: .grow, out: .grow)])

        case .circleCallout:
            let label = value("text")
            let d = 0.3, cx = 0.1, cy = 0.0
            var ring = c.shape(.ellipse, cx, cy, d, d, stroke: accent, strokeWidth: 0.012, shadow: c.glow(accent))
            ring.animate(in: .grow, out: .fade, timing: timing, canvas: c)
            shapes("Circle", [ring])
            let size = fit(label, 0.04, c.safeWidth / 2)
            let lw = w(label, size) + 0.08
            group(label, field: "text", label, cx, cy - d / 2 - 0.06, size: size, animation: popIn,
                  shapes: [shape(.roundedRectangle, 0, 0, lw, 0.07, corner: 0.4, fill: accent, in: .grow, out: .grow,
                                 delay: 0.15)])

        case .emojiReaction:
            let emoji = value("text"), caption = value("detail")
            let d = 0.36, cx = R - d / 2, cy = (T + B) / 2 - 0.05
            shapes("Burst", [
                shape(.star, cx, cy, d, d, fill: accent.withAlpha(0.45), sides: 10, innerRatio: 0.6, in: .spin, out: .grow),
            ])
            let es = fit(emoji, 0.2, c.safeWidth), cs = fit(caption, 0.04, c.safeWidth)
            text("text", emoji, inside(cx, w(emoji, es)), cy, size: es, animation: bounceIn)
            text("detail", caption, inside(cx, w(caption, cs)), cy + d / 2 + 0.04, size: cs, animation: fadeIn,
                 outline: .black)
        }
    }

    /// Kill-feed rows in the top right: the player, an arrow, an opponent; one row a line, each a moment later.
    mutating func killRows(_ opponents: [String]) {
        let player = value("text")
        let rows = opponents.filter { !$0.isEmpty }
        let size = 0.03, h = 0.065, pad = 0.03, arrow = 0.05
        let ps = fit(player, size, c.safeWidth / 2 - 0.1)
        var list: [GraphicShape] = []
        var words: [(String?, String, Double, Double, Double, RGBA, Double)] = []
        for (i, opponent) in (rows.isEmpty ? [""] : rows).enumerated() {
            let os = fit(opponent, size, c.safeWidth / 2 - 0.1)
            let wa = w(player, ps), wb = w(opponent, os)
            let bw = max(0.4, wa + wb + pad * 4 + arrow)
            let left = c.safeRight - bw, cy = c.safeTop + h / 2 + Double(i) * (h + 0.015)
            let delay = 0.3 * Double(i)
            list.append(shape(.roundedRectangle, left + bw / 2, cy, bw, h, corner: 0.15, fill: RGBA(0, 0, 0, 0.6),
                              in: .reveal, out: .fade, delay: delay, inLength: 0.15))
            list.append(shape(.rectangle, left + 0.003, cy, 0.006, h, fill: accent, in: .fade, out: .fade, delay: delay,
                              inLength: 0.1))
            let ax = left + pad + wa + pad + arrow / 2
            list.append(shape(.arrow, ax, cy, arrow, 0, stroke: .white, strokeWidth: 0.006, in: .fade, out: .fade,
                              delay: delay, inLength: 0.15))
            words.append(("text", player, left + pad + wa / 2, cy, ps, accent, delay))
            words.append((i == 0 ? "detail" : i == 1 ? "second" : "third", opponent, ax + arrow / 2 + pad + wb / 2, cy,
                          os, .white, delay))
        }
        shapes(template.title, list)
        for (field, words, x, y, size, color, delay) in words {
            let anim = TitleAnimation(inStyle: .fade, outStyle: .fade,
                                      inDuration: Time(seconds: timing.len(0.15) + timing.delay(delay)),
                                      outDuration: Time(seconds: timing.len(0.3)))
            text(field, words, x, y, size: size, color: color, animation: anim)
        }
    }

    /// A frame for a 4:3 camera picture: in a corner of a wide or square frame, across the top of a tall one.
    mutating func camera() {
        let label = value("text")
        let portrait = c.format == .portrait
        let cw = portrait ? c.safeWidth : (c.format == .square ? 0.42 : 0.533)
        let ch = cw * 3 / 4
        let plate = template == .webcamNamePlate ? 0.07 : 0
        let right = template == .webcamNeon || template == .webcamCorners
        let cx = portrait ? 0 : right ? c.safeRight - cw / 2 : c.safeLeft + cw / 2
        let cy: Double
        if portrait || template == .webcamCorners { cy = c.safeTop + ch / 2 } else { cy = c.safeBottom - ch / 2 - plate / 2 }
        let size = fit(label, 0.03, cw - 0.06)
        let tagW = w(label, size) + 0.06
        switch template {
        case .facecamFrame:
            shapes("Facecam frame", [
                shape(.roundedRectangle, cx, cy, cw, ch, corner: 0.06, stroke: accent, strokeWidth: 0.008,
                      shadow: c.glow(accent.withAlpha(0.6)), in: .fade, out: .fade),
            ])
            if !label.isEmpty {
                group(label, field: "text", label, cx, cy - ch / 2, size: size, animation: popIn,
                      shapes: [shape(.roundedRectangle, 0, 0, tagW, 0.045, corner: 0.3, fill: accent, in: .grow,
                                     out: .fade)])
            }
        case .webcamNeon:
            shapes("Neon camera frame", [
                shape(.roundedRectangle, cx, cy, cw, ch, corner: 0.08, stroke: accent, strokeWidth: 0.008,
                      shadow: c.glow(accent, radius: 0.03), in: .fade, out: .fade),
                shape(.roundedRectangle, cx, cy, cw - 0.03, ch - 0.03, corner: 0.08, stroke: second,
                      strokeWidth: 0.003, shadow: c.glow(second, radius: 0.012), in: .fade, out: .fade, delay: 0.15),
            ])
            if !label.isEmpty {
                group(label, field: "text", label, cx, cy + ch / 2, size: size, color: accent, animation: fadeIn,
                      shapes: [shape(.roundedRectangle, 0, 0, tagW, 0.045, corner: 0.5, fill: dark, stroke: accent,
                                     strokeWidth: 0.003, in: .grow, out: .fade)])
            }
        case .webcamCorners:
            let arm = min(0.08, cw / 4), t = 0.008
            var list: [GraphicShape] = []
            let l = cx - cw / 2, r = cx + cw / 2, top = cy - ch / 2, bottom = cy + ch / 2
            for (x, y, sx, sy) in [(l, top, 1.0, 1.0), (r, top, -1.0, 1.0), (l, bottom, 1.0, -1.0), (r, bottom, -1.0, -1.0)] {
                var a = c.line(from: (x, y), to: (x + sx * arm, y), color: accent, width: t)
                var b = c.line(from: (x, y), to: (x, y + sy * arm), color: accent, width: t)
                a.animate(in: .grow, out: .fade, timing: timing, canvas: c)
                b.animate(in: .grow, out: .fade, timing: timing, canvas: c)
                list += [a, b]
            }
            shapes("Corner camera frame", list)
            if !label.isEmpty {
                group(label, field: "text", label, cx, cy + ch / 2 + 0.04, size: size, animation: fadeIn,
                      shapes: [shape(.roundedRectangle, 0, 0, tagW, 0.045, corner: 0.3, fill: dark, in: .grow,
                                     out: .fade)])
            }
        default:
            shapes("Camera frame", [
                shape(.roundedRectangle, cx, cy, cw, ch, corner: 0.05, stroke: accent, strokeWidth: 0.012,
                      shadow: c.shadow(), in: .fade, out: .fade),
            ])
            if !label.isEmpty {
                group(label, field: "text", label, cx, cy + ch / 2, size: fit(label, 0.036, cw - 0.06), animation: slideIn,
                      shapes: [shape(.rectangle, 0, 0, cw, plate, fill: accent, in: .reveal, out: .fade)])
            }
        }
    }

    /// Two places for videos to watch next, a round subscribe button and a title: side by side in a wide or square
    /// frame, one above the other in a tall one.
    mutating func endScreen() {
        let title = value("text"), button = value("detail")
        let labels = [("video1", value("video1")), ("video2", value("video2"))]
        let bw: Double, bh: Double, centres: [(Double, Double)], circle: (Double, Double, Double)
        switch c.format {
        case .landscape:
            bw = 0.66; bh = bw * 9 / 16
            centres = [(-0.39, 0), (0.39, 0)]; circle = (0, 0.3, 0.2)
        case .square:
            bw = 0.4; bh = bw * 9 / 16
            centres = [(-0.22, 0), (0.22, 0)]; circle = (0, 0.25, 0.16)
        case .portrait:
            bw = 0.8; bh = bw * 9 / 16
            centres = [(0, -0.33), (0, 0.15)]; circle = (0, 0.55, 0.18)
        }
        var list = [shape(.rectangle, 0, 0, c.halfW * 2, c.halfH * 2,
                          gradient: GraphicGradient(colors: [RGBA(0.05, 0.05, 0.08), accent.mixed(with: .black, amount: 0.75)],
                                                    angle: 90),
                          in: .fade, out: .fade, inLength: 0.5)]
        for (i, p) in centres.enumerated() {
            list.append(shape(.roundedRectangle, p.0, p.1, bw, bh, corner: 0.06, fill: RGBA(1, 1, 1, 0.08),
                              stroke: .white.withAlpha(0.8), strokeWidth: 0.004, in: .grow, out: .fade,
                              delay: 0.2 + 0.15 * Double(i)))
        }
        shapes("End screen", list)
        text("text", title, 0, centres.map(\.1).min()! - bh / 2 - 0.07,
             size: fit(title, 0.07, c.safeWidth), animation: slideIn)
        for (i, label) in labels.enumerated() {
            text(label.0, label.1, centres[i].0, centres[i].1, size: fit(label.1, 0.035, bw - 0.06), color: soft,
                 animation: fadeIn)
        }
        if !button.isEmpty {
            // Round, or a pill when the words are longer.
            let size = fit(button, 0.03, c.safeWidth - 0.06)
            let bw = min(c.safeWidth, max(circle.2, w(button, size) + 0.06))
            group(button, field: "detail", button, circle.0, circle.1, size: size, animation: popIn,
                  shapes: [shape(.roundedRectangle, 0, 0, bw, circle.2, corner: 0.5, fill: RGBA(0.85, 0.05, 0.05),
                                 stroke: .white, strokeWidth: 0.004, in: .grow, out: .grow, delay: 0.5)])
        }
    }
}
