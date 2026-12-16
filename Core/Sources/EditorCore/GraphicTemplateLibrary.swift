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
        let length = max(duration ?? referenceDuration, Time(flicks: 1))
        var b = TemplateBuilder(template: self, options: options, canvas: TemplateCanvas(aspect: aspect),
                                timing: TemplateTiming(duration: length, reference: referenceDuration,
                                                       inSpeed: options.inSpeed, outSpeed: options.outSpeed))
        b.build()
        return b.placedParts()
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

    let dark = RGBA(0.035, 0.047, 0.08, 0.95)
    let soft = RGBA(0.83, 0.88, 0.94)

    init(template: GraphicTemplate, options: TemplateOptions, canvas: TemplateCanvas, timing: TemplateTiming) {
        self.template = template; self.options = options; self.c = canvas; self.timing = timing
        accent = options.accent.clamped()
        second = (options.secondary ?? template.defaultSecondary).clamped()
    }

    /// Move and scale all layers as one object, keeping edge-anchored graphics
    /// on their margin. The resulting parts use ordinary editable transforms.
    func placedParts() -> [TemplatePart] {
        let scale = options.scale.isFinite ? min(max(options.scale, 0.25), 3) : 1
        let dx = options.offsetX.isFinite ? min(max(options.offsetX, -1), 1) : 0
        let dy = options.offsetY.isFinite ? min(max(options.offsetY, -1), 1) : 0
        guard scale != 1 || dx != 0 || dy != 0 else { return parts }
        let anchor: (Double, Double)
        switch template {
        case .lowerThird, .lowerThirdNeon, .lowerThirdSplit, .lowerThirdMinimal, .lowerThirdBadge,
             .socialHandle, .chatBubble: anchor = (L, B)
        case .subscribeButton: anchor = (R, B)
        case .likeSubscribeBar, .followReminder: anchor = (0, B)
        case .killFeed, .killFeedStack, .countUpTimer: anchor = (R, T)
        case .scoreboard, .followerAlert: anchor = (0, T)
        case .liveBadge, .clipOfTheWeek, .highlightTag: anchor = (L, T)
        case .progressBar: anchor = (0, c.format == .portrait ? -c.halfH : c.halfH)
        case .playerCard, .chapterHeader: anchor = (L, 0)
        case .facecamFrame, .webcamNamePlate: anchor = c.format == .portrait ? (0, T) : (L, B)
        case .webcamNeon: anchor = c.format == .portrait ? (0, T) : (R, B)
        case .webcamCorners: anchor = c.format == .portrait ? (0, T) : (R, T)
        case .emojiReaction: anchor = (R, 0)
        default: anchor = (0, 0)
        }
        let x = c.fx(anchor.0) * (1 - scale) + dx
        let y = c.fy(anchor.1) * (1 - scale) + dy
        return parts.map { part in
            var moved = part
            moved.transform = ClipTransform(x: part.transform.x * scale + x,
                                            y: part.transform.y * scale + y, scale: part.transform.scale * scale)
            return moved
        }
    }

    var L: Double { c.safeLeft }
    var R: Double { c.safeRight }
    var T: Double { c.safeTop }
    var B: Double { c.safeBottom }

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
               outline: RGBA? = nil, glow: RGBA? = nil, secondary: Bool = false) -> TitleContent {
        // Titles are at least 1% of the frame high (`TitleContent.clamped`).
        let font = secondary && options.fontName == "AvenirNext-Heavy" ? "AvenirNext-Medium" : options.fontName
        var t = TitleContent(text: text, fontName: font, size: max(c.fy(size), 0.01), color: color, animation: animation)
        if let outline { t.outline = outline; t.outlineWidth = 0.1 }
        if let glow {
            t.shadow = glow; t.shadowRadius = 0.35; t.shadowOffsetX = 0; t.shadowOffsetY = 0
        } else {
            t.shadow = RGBA(0, 0, 0, 0.45); t.shadowRadius = 0.12; t.shadowOffsetY = 0.04
        }
        return t
    }

    /// Shapes alone, laid out on the whole frame.
    mutating func shapes(_ name: String, _ layers: [GraphicShape], plates: Int = 0) {
        let list = options.showBackground ? layers : Array(layers.dropFirst(plates))
        guard !list.isEmpty else { return }
        parts.append(TemplatePart(name: name, title: words("", size: 0.05), graphic: GraphicContent(shapes: list),
                                  transform: .identity))
    }

    /// The smallest editable font is one percent of the frame. Use a standard
    /// clip scale for an unusually long field in a narrow slot, such as a score.
    func typePlacement(_ cx: Double, _ cy: Double, size: Double) -> ClipTransform {
        var t = c.at(cx, cy)
        t.scale = min(1, max(0.01, c.fy(size) / 0.01))
        return t
    }

    /// Omit empty fields.
    mutating func text(_ field: String?, _ text: String, _ cx: Double, _ cy: Double, size: Double, color: RGBA = .white,
                       animation: TitleAnimation, outline: RGBA? = nil, glow: RGBA? = nil, secondary: Bool = false) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        parts.append(TemplatePart(name: text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text,
                                  title: words(text, size: size, color: color, animation: animation, outline: outline,
                                               glow: glow, secondary: secondary),
                                  graphic: nil, transform: typePlacement(cx, cy, size: size), field: field))
    }

    /// Shapes drawn around (`cx`, `cy`) (made around the centre, moved there by the clip) with words or a clock
    /// over them: a button and its label.
    mutating func group(_ name: String, field: String?, _ text: String, _ cx: Double, _ cy: Double, size: Double,
                        color: RGBA = .white, animation: TitleAnimation = .none, shapes layers: [GraphicShape],
                        counter: GraphicCounter? = nil, outline: RGBA? = nil, plates: Int = 0) {
        var list = options.showBackground ? layers : Array(layers.dropFirst(plates))
        guard !list.isEmpty || counter != nil || !text.isEmpty else { return }
        let placement = typePlacement(cx, cy, size: size)
        if placement.scale < 1, !list.isEmpty {
            // Reserve the plate's full size even when only the lettering must shrink.
            parts.append(TemplatePart(name: name, title: words("", size: 0.05), graphic: GraphicContent(shapes: list),
                                      transform: c.at(cx, cy)))
            list = []
            guard !text.isEmpty || counter != nil else { return }
        }
        parts.append(TemplatePart(name: name, title: words(text, size: size, color: color, animation: animation,
                                                           outline: outline),
                                  graphic: list.isEmpty && counter == nil ? nil : GraphicContent(shapes: list, counter: counter),
                                  transform: placement, field: field))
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

    var slideIn: TitleAnimation { timing.title(.slideUp, .slideDown) }
    var fadeIn: TitleAnimation { timing.title(.fade, .fade, in: 0.25) }
    var popIn: TitleAnimation { timing.title(.pop, .pop, in: 0.3, out: 0.2) }
    var bounceIn: TitleAnimation { timing.title(.bounce, .pop, in: 0.5, out: 0.25) }

    /// White on dark plates, ink on light ones. Without a plate use the title shadow.
    func ink(on color: RGBA) -> RGBA {
        guard options.showBackground, color.alpha > 0.5 else { return .white }
        func linear(_ u: Double) -> Double { u <= 0.04045 ? u / 12.92 : pow((u + 0.055) / 1.055, 2.4) }
        let y = 0.2126 * linear(color.red) + 0.7152 * linear(color.green) + 0.0722 * linear(color.blue)
        return y > 0.19 ? RGBA(0.025, 0.035, 0.055) : .white
    }

    /// Keep a user's very dark accent legible on a dark plate.
    func bright(_ color: RGBA) -> RGBA {
        max(color.red, color.green, color.blue) < 0.62 ? color.mixed(with: .white, amount: 0.62) : color
    }

    func stripe(_ x: Double, _ y: Double, _ width: Double, _ height: Double, _ color: RGBA,
                delay: Double = 0, tilt: Double = 0) -> GraphicShape {
        let motion: ShapeMotion = width >= height ? .reveal : .open
        return shape(.rectangle, x, y, width, height, fill: color, rotation: tilt, in: motion, out: motion,
                     delay: delay, inLength: 0.32, outLength: 0.22)
    }

    func dot(_ x: Double, _ y: Double, _ diameter: Double, _ color: RGBA, delay: Double = 0) -> GraphicShape {
        shape(.ellipse, x, y, diameter, diameter, fill: color, in: .grow, out: .grow, delay: delay, inLength: 0.25)
    }

    /// Choose an accent that remains readable on a custom plate.
    func lettering(_ color: RGBA, over plate: RGBA) -> RGBA {
        if ink(on: plate) == .white { return bright(color) }
        return color.mixed(with: .black, amount: 0.65)
    }

    // MARK: The designs

    mutating func build() {
        switch template {
        case .lowerThird, .lowerThirdNeon, .lowerThirdSplit, .lowerThirdMinimal, .lowerThirdBadge:
            lowerThird()
        case .subscribeButton, .followReminder, .likeSubscribeBar, .socialHandle:
            social()
        case .killFeed, .killFeedStack:
            killRows()
        case .scoreboard, .roundBanner, .punchTitle, .victoryBanner, .clipOfTheWeek, .highlightTag, .playerCard:
            match()
        case .countdown, .countdown321, .countUpTimer, .progressBar, .startingSoon:
            timer()
        case .liveBadge, .chatBubble, .followerAlert:
            alert()
        case .introTitle, .introTitleBold, .chapterHeader, .sectionDivider, .quoteCard:
            titleCard()
        case .facecamFrame, .webcamNeon, .webcamCorners, .webcamNamePlate:
            camera()
        case .endScreen:
            endScreen()
        case .arrowCallout, .circleCallout, .emojiReaction:
            callout()
        }
    }

    // MARK: Lower thirds

    mutating func lowerThird() {
        let name = value("text"), role = value("detail")
        let maxWidth = min(c.safeWidth, 1.15)
        let ns = fit(name, 0.057, maxWidth - 0.13)
        let rs = fit(role, 0.033, maxWidth - 0.13)
        let nw = w(name, ns), rw = w(role, rs)
        let bw = min(maxWidth, max(0.48, max(nw, rw) + 0.13))
        let h = role.isEmpty ? 0.105 : 0.158
        let cx = L + bw / 2, cy = B - h / 2
        let nameY = role.isEmpty ? cy : cy - 0.024
        let detailY = cy + 0.036
        switch template {
        case .lowerThird:
            // An offset rail wipes on first. The small square closes the rule on the right.
            let surface = GraphicGradient(colors: [second, second.mixed(with: accent, amount: 0.12)], angle: 12)
            shapes("Lower third", [
                shape(.rectangle, cx, cy, bw, h, gradient: surface, shadow: c.shadow(), in: .reveal, out: .reveal,
                      delay: 0.04, inLength: 0.38),
                stripe(L + 0.006, cy, 0.012, h, accent),
                stripe(L + 0.061, B - 0.002, 0.11, 0.004, accent, delay: 0.16),
                stripe(L + bw - 0.024, B - 0.024, 0.012, 0.012, accent, delay: 0.32),
            ], plates: 1)
            text("text", name, L + 0.052 + nw / 2, nameY, size: ns, color: ink(on: second), animation: slideIn)
            text("detail", role, L + 0.052 + rw / 2, detailY, size: rs, color: ink(on: second),
                 animation: timing.title(.fade, .fade, in: 0.48), secondary: true)

        case .lowerThirdNeon:
            // Cyan and violet travel from opposite ends of the same dark glass strip.
            let top = cy - h / 2
            let outer = GraphicGradient(colors: [accent, second])
            shapes("Neon lower third", [
                shape(.roundedRectangle, cx, cy, bw, h, corner: 0.09, fill: dark, shadow: c.shadow(),
                      in: .stretch, out: .stretch),
                shape(.rectangle, cx, B - 0.0025, bw - 0.026, 0.005, gradient: outer,
                      shadow: c.glow(accent.withAlpha(0.7), radius: 0.012), in: .reveal, out: .reveal, delay: 0.12),
                shape(.rectangle, cx, top + 0.0025, bw - 0.026, 0.005, gradient: outer, rotation: 180,
                      in: .reveal, out: .reveal, delay: 0.17),
                dot(L + 0.024, cy, 0.011, bright(accent), delay: 0.32),
                dot(L + bw - 0.024, cy, 0.011, bright(second), delay: 0.38),
            ], plates: 1)
            text("text", name, cx, nameY, size: ns, animation: timing.title(.scaleUp, .fade), glow: accent)
            text("detail", role, cx, detailY, size: rs, color: bright(second), animation: fadeIn, secondary: true)

        case .lowerThirdSplit:
            let w1 = min(maxWidth, max(0.29, nw + 0.1)), w2 = min(maxWidth - 0.024, max(0.2, rw + 0.09))
            let y = B - (role.isEmpty ? 0.046 : 0.108)
            var list = [shape(.rectangle, L + w1 / 2, y, w1, 0.092, fill: accent, shadow: c.shadow(),
                              in: .slide(-0.15, 0), out: .slide(-0.15, 0))]
            if !role.isEmpty {
                list.append(shape(.rectangle, L + 0.024 + w2 / 2, B - 0.031, w2, 0.062, fill: second,
                                  in: .slide(-0.1, 0), out: .slide(-0.1, 0), delay: 0.11))
            }
            let plates = list.count
            list.append(stripe(L + 0.018, y, 0.006, 0.054, second, delay: 0.19))
            list.append(stripe(L + w1 - 0.018, y, 0.006, 0.054, second, delay: 0.24))
            shapes("Split lower third", list, plates: plates)
            text("text", name, L + w1 / 2, y, size: ns, color: ink(on: accent), animation: fadeIn)
            text("detail", role, L + 0.024 + w2 / 2, B - 0.031, size: rs, color: ink(on: second),
                 animation: timing.title(.fade, .fade, in: 0.43), secondary: true)

        case .lowerThirdMinimal:
            let line = max(0.13, min(0.32, nw * 0.62))
            let markY = B - h + 0.008
            shapes("Signature rule", [
                stripe(L + line / 2, markY, line, 0.004, accent),
                dot(L + line + 0.017, markY, 0.008, second, delay: 0.27),
            ])
            text("text", name, L + nw / 2, nameY + 0.008, size: ns, animation: slideIn)
            text("detail", role, L + rw / 2, detailY + 0.01, size: rs, color: bright(second),
                 animation: timing.title(.fade, .fade, in: 0.5), secondary: true)

        case .lowerThirdBadge:
            let tag = value("tag")
            let tagSize = fit(tag, 0.034, 0.16)
            let d = max(0.15, w(tag, tagSize) + 0.075)
            let available = maxWidth - d - 0.094
            let nameSize = fit(name, 0.054, available), handleSize = fit(role, 0.031, available)
            let width = min(maxWidth - d, max(0.32, w(name, nameSize) + 0.09, w(role, handleSize) + 0.09))
            let y = B - 0.081, x = L + d + width / 2
            shapes("Badge lower third", [
                shape(.rectangle, x, y, width, 0.131, fill: second, shadow: c.shadow(),
                      in: .reveal, out: .reveal, delay: 0.13),
                stripe(L + d + 0.011, y, 0.004, 0.093, accent, delay: 0.25),
                stripe(L + d + width - 0.03, y + 0.063, 0.06, 0.005, accent, delay: 0.35),
            ], plates: 1)
            group("Badge", field: "tag", tag, L + d / 2, y, size: tagSize, color: ink(on: accent),
                  animation: popIn, shapes: [
                    shape(.polygon, 0, 0, d, 0.16, fill: accent, shadow: c.shadow(), sides: 6, in: .spin, out: .grow),
                    shape(.polygon, 0, 0, d - 0.025, 0.135, stroke: ink(on: accent).withAlpha(0.55),
                          strokeWidth: 0.002, sides: 6, in: .grow, out: .grow, delay: 0.15),
                  ])
            text("text", name, x, role.isEmpty ? y : y - 0.021, size: nameSize, color: ink(on: second), animation: slideIn)
            text("detail", role, x, y + 0.034, size: handleSize, color: ink(on: second), animation: fadeIn, secondary: true)
        default: break
        }
    }

    // MARK: Social

    mutating func social() {
        let label = value("text"), detail = value("detail")
        switch template {
        case .subscribeButton:
            let size = fit(label, 0.042, c.safeWidth - 0.17)
            let bw = min(c.safeWidth, max(0.37, w(label, size) + 0.17))
            let cx = R - bw / 2, y = B - 0.055
            // The button text shares the local origin with the centred title.
            let left = -bw / 2 + 0.041
            group("Subscribe", field: "text", label, cx + 0.032, y, size: size, color: ink(on: second), animation: popIn,
                  shapes: [
                    shape(.roundedRectangle, -0.032, 0, bw, 0.105, corner: 0.17, fill: second, shadow: c.shadow(),
                          in: .grow, out: .grow),
                    shape(.ellipse, left - 0.019, 0, 0.06, 0.06, fill: accent, in: .grow, out: .grow, delay: 0.1),
                    shape(.polygon, left - 0.018, 0, 0.029, 0.031, fill: second, rotation: 90, sides: 3,
                          in: .grow, out: .grow, delay: 0.19),
                  ], plates: 1)
        case .followReminder:
            let size = fit(label, 0.042, c.safeWidth - 0.17), sub = fit(detail, 0.03, c.safeWidth - 0.17)
            let bw = min(c.safeWidth, max(0.41, w(label, size) + 0.17, w(detail, sub) + 0.17))
            let h = detail.isEmpty ? 0.106 : 0.138, cy = B - h / 2
            shapes("Follow reminder", [
                shape(.roundedRectangle, 0, cy, bw, h, corner: 0.16, fill: second, shadow: c.shadow(),
                      in: .slide(0, 0.09), out: .slide(0, 0.09)),
                shape(.star, -bw / 2 + 0.072, cy, 0.068, 0.068, fill: accent, sides: 4, innerRatio: 0.38,
                      in: .spin, out: .spin, delay: 0.12),
                dot(-bw / 2 + 0.102, cy - 0.026, 0.011, accent, delay: 0.3),
                dot(-bw / 2 + 0.043, cy + 0.022, 0.008, accent, delay: 0.35),
            ], plates: 1)
            text("text", label, 0.04, detail.isEmpty ? cy : cy - 0.02, size: size, color: ink(on: second), animation: slideIn)
            text("detail", detail, 0.04, cy + 0.026, size: sub, color: ink(on: second), animation: fadeIn, secondary: true)

        case .likeSubscribeBar:
            let items = [("text", label), ("detail", detail), ("third", value("third"))].filter { !$0.1.isEmpty }
            let sizes = items.map { fit($0.1, 0.037, c.safeWidth - 0.11) }
            let widths = zip(items, sizes).map { min(c.safeWidth, w($0.1, $1) + 0.11) }
            let gap = 0.013
            let row = widths.reduce(0, +) + gap * Double(max(0, items.count - 1))
            var x = -row / 2
            for (i, item) in items.enumerated() {
                let top = row > c.safeWidth || c.format == .portrait
                let cx = top ? 0 : x + widths[i] / 2
                let cy = B - 0.048 - (top ? Double(items.count - 1 - i) * 0.108 : 0)
                x += widths[i] + gap
                let delay = 0.11 * Double(i)
                let fill = item.0 == "third" ? accent : second
                let light = ink(on: fill)
                group(item.1, field: item.0, item.1, cx, cy, size: sizes[i], color: light,
                      animation: timing.title(.scaleUp, .fade, in: 0.31 + delay), shapes: [
                        shape(.roundedRectangle, 0, 0, widths[i], 0.092, corner: 0.45, fill: fill,
                              shadow: c.shadow(), in: .grow, out: .grow, delay: delay),
                        stripe(0, 0.032, widths[i] * 0.3, 0.003, item.0 == "third" ? light : accent, delay: delay + 0.24),
                      ], plates: 1)
            }

        case .socialHandle:
            let size = fit(label, 0.042, c.safeWidth - 0.14)
            let bw = min(c.safeWidth, w(label, size) + 0.14)
            let x = L + bw / 2, y = B - 0.045
            shapes("Social handle", [
                shape(.roundedRectangle, x, y, bw, 0.09, corner: 0.5, fill: second, shadow: c.shadow(),
                      in: .reveal, out: .reveal),
                shape(.ellipse, L + 0.046, y, 0.05, 0.05, stroke: accent, strokeWidth: 0.004,
                      in: .grow, out: .grow, delay: 0.08),
                dot(L + 0.046, y, 0.022, accent, delay: 0.2),
            ], plates: 1)
            text("text", label, x + 0.023, y, size: size, color: ink(on: second), animation: fadeIn)
            let sub = fit(detail, 0.032, c.safeWidth)
            text("detail", detail, L + w(detail, sub) / 2, y - 0.077, size: sub, animation: slideIn, secondary: true)
        default: break
        }
    }

    // MARK: Match graphics

    /// A right-aligned stack with a shared score column. Omitted fields keep their own identity.
    mutating func killRows() {
        let player = value("text")
        let fields = template == .killFeed ? ["detail"] : ["detail", "second", "third"]
        var rows = fields.filter { !value($0).isEmpty }
        if rows.isEmpty { rows = ["detail"] }
        let maxText = (c.safeWidth - 0.166) / 2
        let ps = fit(player, 0.033, maxText)
        let os = rows.map { fit(value($0), 0.033, maxText) }
        let leftW = min(maxText, max(0.13, w(player, ps)))
        let rightW = min(maxText, max(0.13, zip(rows, os).map { w(value($0), $1) }.max() ?? 0))
        let bw = leftW + rightW + 0.166, x = R - bw / 2, split = R - rightW - 0.083
        var panels = [GraphicShape](), details = [GraphicShape]()
        for i in rows.indices {
            let cy = T + 0.036 + Double(i) * 0.081, delay = 0.14 * Double(i)
            panels.append(shape(.rectangle, x, cy, bw, 0.072, fill: dark, shadow: c.shadow(),
                                in: .slide(0.09, 0), out: .slide(0.09, 0), delay: delay))
            details.append(stripe(R - bw + 0.003, cy, 0.006, 0.072, accent, delay: delay + 0.08))
            details.append(stripe(R - 0.003, cy, 0.006, 0.072, second, delay: delay + 0.12))
            details.append(shape(.arrow, split, cy, 0.048, 0, stroke: .white, strokeWidth: 0.004,
                                 in: .reveal, out: .fade, delay: delay + 0.15, inLength: 0.18))
            if template == .killFeedStack {
                details.append(stripe(R - 0.016, cy, 0.004, 0.014 + 0.012 * Double(i), second,
                                      delay: delay + 0.19))
            }
        }
        shapes(template.title, panels + details, plates: panels.count)
        for (i, field) in rows.enumerated() {
            let cy = T + 0.036 + Double(i) * 0.081
            let anim = timing.title(.fade, .fade, in: 0.24 + Double(i) * 0.17)
            text("text", player, split - 0.052 - leftW / 2, cy, size: ps, color: bright(accent), animation: anim)
            text(field, value(field), split + 0.052 + rightW / 2, cy, size: os[i], animation: anim, secondary: true)
        }
    }

    mutating func match() {
        let title = value("text"), sub = value("detail")
        switch template {
        case .scoreboard:
            let middle = 0.232, top = T + 0.062
            let available = (c.safeWidth - middle) / 2
            let leftSize = fit(title, 0.04, available - 0.068)
            let rightSize = fit(sub, 0.04, available - 0.068)
            let side = min(available, max(0.27, max(w(title, leftSize), w(sub, rightSize)) + 0.068))
            let x = (middle + side) / 2
            var panels = [
                shape(.rectangle, 0, top, 2 * side + middle, 0.095, fill: dark, shadow: c.shadow(),
                      in: .stretch, out: .stretch),
                shape(.rectangle, 0, top, middle, 0.124, fill: RGBA(0.025, 0.032, 0.046),
                      in: .open, out: .open, delay: 0.12),
            ]
            let round = value("round")
            let rs = fit(round, 0.027, min(0.42, c.safeWidth - 0.065))
            let roundWidth = min(c.safeWidth, max(0.225, w(round, rs) + 0.065))
            if !round.isEmpty {
                panels.append(shape(.rectangle, 0, top + 0.09, roundWidth, 0.049, fill: dark, in: .open,
                                    out: .open, delay: 0.21))
            }
            shapes("Scoreboard", panels + [
                stripe(-x, top + 0.045, side, 0.006, accent, delay: 0.08, tilt: 180),
                stripe(x, top + 0.045, side, 0.006, second, delay: 0.08),
                stripe(-x - side / 2 + 0.004, top, 0.008, 0.095, accent, delay: 0.24),
                stripe(x + side / 2 - 0.004, top, 0.008, 0.095, second, delay: 0.24),
                stripe(0, top, 0.003, 0.057, soft, delay: 0.19, tilt: 12),
            ], plates: panels.count)
            text("text", title, -x, top, size: leftSize, animation: fadeIn)
            text("detail", sub, x, top, size: rightSize, animation: fadeIn)
            for (id, offset, color) in [("score1", -0.058, accent), ("score2", 0.058, second)] {
                let score = value(id)
                text(id, score, offset, top, size: fit(score, 0.066, 0.09), color: bright(color), animation: popIn)
            }
            text("round", round, 0, top + 0.09, size: rs, color: soft, animation: fadeIn, secondary: true)

        case .roundBanner:
            let ts = fit(title, 0.104, c.safeWidth - 0.21)
            let ss = fit(sub, 0.035, c.safeWidth - 0.21)
            let width = min(c.safeWidth, max(0.67, w(title, ts) + 0.21, w(sub, ss) + 0.21))
            let h = sub.isEmpty ? 0.17 : 0.23
            var list = [shape(.rectangle, 0, 0, width, h, fill: second, shadow: c.shadow(), in: .open, out: .open)]
            for sign in [-1.0, 1.0] {
                let edge = sign * (width / 2 - 0.038)
                list.append(stripe(edge, 0, 0.011, h * 0.6, accent, delay: 0.12, tilt: 14))
                list.append(stripe(edge - sign * 0.026, 0, 0.005, h * 0.6, accent, delay: 0.18, tilt: 14))
            }
            shapes("Round banner", list, plates: 1)
            text("text", title, 0, sub.isEmpty ? 0 : -0.024, size: ts, color: ink(on: second), animation: popIn)
            text("detail", sub, 0, 0.064, size: ss, color: lettering(accent, over: second), animation: slideIn, secondary: true)

        case .punchTitle:
            let scale = min(1, (B - T) / 0.788)
            let d = min(0.67, c.safeWidth - 0.06) * scale
            let ts = fit(title, 0.17, c.safeWidth - 0.065)
            let y = (T + B) / 2 - (sub.isEmpty ? 0 : 0.038 * scale)
            var list = [
                shape(.star, 0, y, d, d * 0.88, fill: accent, rotation: -8, sides: 12, innerRatio: 0.69,
                      in: .spin, out: .grow),
                shape(.star, 0, y, d * 0.81, d * 0.71, fill: second, rotation: 7, sides: 12, innerRatio: 0.67,
                      in: .spin, out: .grow, delay: 0.055),
            ]
            for (i, angle) in [-153.0, -128, -48, -23, 28, 143].enumerated() {
                let r = angle * .pi / 180
                list.append(stripe(cos(r) * 0.369 * scale, y + sin(r) * 0.329 * scale, 0.082 * scale, 0.013, accent,
                                   delay: 0.13 + Double(i) * 0.018, tilt: angle))
            }
            shapes("Impact rays", list, plates: 2)
            text("text", title, 0, y, size: ts, animation: bounceIn, outline: .black)
            text("detail", sub, 0, y + 0.357 * scale, size: fit(sub, 0.044, c.safeWidth), animation: fadeIn, outline: .black)

        case .victoryBanner:
            let width = min(1.25, c.safeWidth)
            let h = 0.181
            let center = sub.isEmpty ? 0 : -0.038
            let ts = fit(title, 0.125, width - 0.12)
            let gradient = GraphicGradient(colors: [second, accent, second])
            shapes("Victory", [
                shape(.rectangle, 0, center, width, h, fill: dark, shadow: c.shadow(), in: .stretch, out: .stretch),
                shape(.rectangle, 0, center - h / 2, width, 0.009, gradient: gradient,
                      in: .stretch, out: .stretch, delay: 0.08),
                shape(.rectangle, 0, center + h / 2, width, 0.009, gradient: gradient,
                      in: .stretch, out: .stretch, delay: 0.12),
                shape(.star, 0, center - 0.155, 0.084, 0.084, fill: accent, shadow: c.glow(accent.withAlpha(0.4)),
                      in: .grow, out: .grow, delay: 0.24),
                shape(.star, -0.086, center - 0.142, 0.047, 0.047, fill: second, in: .grow, out: .grow, delay: 0.31),
                shape(.star, 0.086, center - 0.142, 0.047, 0.047, fill: second, in: .grow, out: .grow, delay: 0.31),
            ], plates: 1)
            text("text", title, 0, center, size: ts, color: bright(accent), animation: timing.title(.scaleUp, .pop))
            text("detail", sub, 0, center + 0.156, size: fit(sub, 0.054, width), animation: slideIn)

        case .clipOfTheWeek:
            let ts = fit(title, 0.042, c.safeWidth - 0.16)
            let ss = fit(sub, 0.031, c.safeWidth - 0.16)
            let width = min(c.safeWidth, max(0.42, w(title, ts) + 0.16, w(sub, ss) + 0.16))
            let h = sub.isEmpty ? 0.097 : 0.138, cy = T + h / 2
            shapes("Weekly highlight", [
                shape(.rectangle, L + width / 2, cy, width, h, fill: second, shadow: c.shadow(), in: .reveal, out: .reveal),
                stripe(L + 0.052, cy, 0.104, h, accent, delay: 0.05),
                shape(.star, L + 0.052, cy, 0.06, 0.06, fill: ink(on: accent), in: .spin, out: .grow, delay: 0.16),
                stripe(L + width - 0.036, T + 0.003, 0.072, 0.006, accent, delay: 0.28),
            ], plates: 1)
            let x = L + (width + 0.104) / 2
            text("text", title, x, sub.isEmpty ? cy : cy - 0.02, size: ts, color: ink(on: second), animation: slideIn)
            text("detail", sub, x, cy + 0.03, size: ss, color: ink(on: second), animation: fadeIn, secondary: true)

        case .highlightTag:
            let size = fit(title, 0.036, c.safeWidth - 0.132), h = 0.074
            let width = min(c.safeWidth, max(0.18, w(title, size) + 0.132)), cy = T + h / 2
            shapes("Replay tag", [
                shape(.rectangle, L + width / 2, cy, width, h, fill: accent, shadow: c.shadow(), in: .reveal, out: .reveal),
                shape(.polygon, L + 0.034, cy, 0.035, 0.035, fill: second, rotation: 90, sides: 3,
                      in: .grow, out: .grow, delay: 0.14),
                shape(.polygon, L + 0.058, cy, 0.035, 0.035, fill: second, rotation: 90, sides: 3,
                      in: .grow, out: .grow, delay: 0.22),
            ], plates: 1)
            text("text", title, L + width / 2 + 0.027, cy, size: size, color: ink(on: accent), animation: fadeIn)

        case .playerCard:
            let stats = value("stats")
            let width = min(0.548, c.safeWidth), x = L + width / 2
            let face = GraphicGradient(colors: [second.mixed(with: accent, amount: 0.2), second], angle: 62)
            var list = [
                shape(.rectangle, x, 0, width, 0.322, gradient: face, shadow: c.shadow(),
                      in: .slide(-0.15, 0), out: .slide(-0.15, 0)),
                stripe(x, 0.039, width - 0.08, 0.003, accent, delay: 0.17),
                stripe(L + 0.004, 0, 0.008, 0.322, accent, delay: 0.05),
            ]
            for i in 0..<3 {
                list.append(stripe(L + 0.041 + Double(i) * 0.021, -0.11, 0.012, 0.032, accent,
                                   delay: 0.17 + Double(i) * 0.06, tilt: 22))
            }
            shapes("Player card", list, plates: 1)
            let label = fit(sub, 0.034, width - 0.17)
            text("detail", sub, L + 0.117 + w(sub, label) / 2, -0.109, size: label,
                 color: ink(on: second), animation: fadeIn, secondary: true)
            text("text", title, x, -0.024, size: fit(title, 0.068, width - 0.07), color: ink(on: second), animation: slideIn)
            text("stats", stats, x, 0.095, size: fit(stats, 0.049, width - 0.07), color: lettering(accent, over: second), animation: popIn)
        default: break
        }
    }

    // MARK: Timers

    mutating func timer() {
        let duration = Time(seconds: timing.duration)
        switch template {
        case .countdown, .countdown321:
            // Two different dials. Fine index marks on the stopwatch, a heavier,
            // breathing rim and just the four cardinal indices on the short cue.
            let cue = template == .countdown321
            let d = cue ? 0.41 : 0.285
            let r = d / 2
            let counter = GraphicCounter(mode: .countdown, format: .seconds)
            let label = value("text")
            let size = fit(counter.text(atClipTime: .zero, clipDuration: duration), cue ? 0.204 : 0.113, d * 0.69)
            let y = (T + B) / 2 + (cue && !label.isEmpty ? 0.05 : 0)
            var rim = shape(.ellipse, 0, 0, d, d, fill: options.showBackground ? second : nil,
                            stroke: accent, strokeWidth: cue ? 0.011 : 0.005, shadow: c.shadow(),
                            in: .grow, out: .grow)
            if cue && timing.animated {
                // Countdown digits change at whole seconds *remaining*. Fit the
                // opening pulse into a partial first second, skipping it for
                // sub-100 ms slivers such as the 3 ms at the start of 90 NTSC frames.
                let remainder = Time(flicks: duration.flicks % Time.perSecond)
                var beats: [Time] = remainder >= Time(seconds: 0.1) ? [.zero] : []
                var beat = remainder
                while beat < duration, beats.count < 240 {
                    beats.append(beat)
                    beat += Time(seconds: 1)
                }
                let settle = Time(seconds: 0.32)
                let opening = remainder > .zero ? min(settle, remainder.scaled(by: 0.5)) : settle
                for (p, full) in [(GraphicParameter.width, c.fx(d)), (.height, c.fy(d))] {
                    var keys: [Keyframe] = []
                    for t in beats {
                        let end = t + (t == .zero ? opening : settle)
                        keys.append(Keyframe(time: t, value: full * 0.84, easing: .overshoot))
                        keys.append(Keyframe(time: end, value: full, easing: .easeIn))
                    }
                    rim.parameters[p.rawValue] = Animatable(value: rim.value(p), keyframes: keys)
                }
            }
            var layers = [rim]
            let n = cue ? 4 : 12
            for i in 0..<n {
                let a = Double(i) * 360 / Double(n)
                let rad = a * Double.pi / 180
                let strong = cue || i % 3 == 0
                let color = strong ? accent : RGBA.white.withAlpha(0.76)
                let radius = r + (cue ? 0.036 : 0.021)
                layers.append(shape(.rectangle, radius * sin(rad), -radius * cos(rad),
                                    cue ? 0.012 : 0.005, strong ? 0.026 : 0.012, fill: color,
                                    rotation: a, in: .grow, out: .grow, delay: Double(i) * (cue ? 0.045 : 0.018)))
            }
            group("Countdown", field: nil, "", 0, y, size: size, color: ink(on: second),
                  animation: cue ? popIn : fadeIn, shapes: layers, counter: counter)
            if cue {
                text("text", label, 0, y - r - 0.103, size: fit(label, 0.05, c.safeWidth),
                     color: bright(accent), animation: slideIn, outline: dark)
            }

        case .countUpTimer:
            let label = value("text")
            let prefix = label.isEmpty ? "" : label + " "
            let clock = GraphicCounter(mode: .countUp, format: .minutesSeconds, prefix: prefix)
            let sample = clock.text(atClipTime: duration, clipDuration: duration)
            let size = fit(sample, 0.04, c.safeWidth - 0.108)
            let width = min(c.safeWidth, w(sample, size) + 0.108), h = 0.084
            let left = -width / 2
            // Keep space for the start tab, even as the minutes roll over.
            let plate = shape(.rectangle, 0, 0, width, h, fill: second, shadow: c.shadow(),
                              in: .reveal, out: .reveal)
            group("Timer", field: "text", "", R - width / 2, T + h / 2, size: size,
                  color: ink(on: second), animation: fadeIn, shapes: [
                    plate,
                    stripe(left + 0.007, 0, 0.014, h, accent, delay: 0.08),
                    stripe(left + 0.024, 0, 0.004, h, accent, delay: 0.14),
                    dot(-left - 0.027, 0, 0.012, accent, delay: 0.2),
                  ], counter: clock, plates: 1)

        case .progressBar:
            let full = c.halfW * 2, h = 0.012
            // Tall video keeps the lower edge clear for platform controls. The
            // colour ramp is revealed on the clip clock, including after a trim.
            let y = c.format == .portrait ? -c.halfH + h / 2 : c.halfH - h / 2
            let back = shape(.rectangle, 0, y, full, h, fill: second.withAlpha(0.66), out: .none)
            let ramp = GraphicGradient(colors: [accent, accent.mixed(with: .white, amount: 0.48)])
            var front = c.shape(.rectangle, 0, y, full, h, gradient: ramp)
            front.revealFollowsClip = timing.animated
            shapes("Progress bar", [back, front], plates: 1)

        case .startingSoon:
            let title = value("text"), detail = value("detail")
            let ts = fit(title, 0.095, c.safeWidth - 0.04)
            let size = min(c.safeWidth, max(0.58, w(title, ts) + 0.055))
            let ramp = GraphicGradient(colors: [second.mixed(with: dark, amount: 0.78), dark,
                                                accent.mixed(with: dark, amount: 0.82)], angle: 35)
            let clock = GraphicCounter(mode: .countdown, format: .minutesSeconds)
            let cs = fit(clock.text(atClipTime: .zero, clipDuration: duration), 0.111, size - 0.12)
            let y = (T + B) / 2
            var layers = [
                shape(.rectangle, 0, 0, 2 * c.halfW, 2 * c.halfH, gradient: ramp,
                      inLength: 0.62, outLength: 0.5),
                shape(.rectangle, 0, y - 0.015, size, 0.005, gradient: GraphicGradient(colors: [accent, second]),
                      in: .stretch, out: .stretch, delay: 0.11),
            ]
            for side in [-1.0, 1.0] {
                for i in 0..<3 {
                    let x = side * (size / 2 - 0.015 - Double(i) * 0.019)
                    layers.append(stripe(x, y + 0.088, 0.007, 0.072 - Double(i) * 0.016,
                                         side < 0 ? accent : second, delay: 0.18 + Double(i) * 0.055, tilt: 15))
                }
            }
            shapes("Starting soon", layers, plates: 1)
            text("text", title, 0, y - 0.114, size: ts, animation: timing.title(.scaleUp, .fade, in: 0.55))
            group("Time left", field: nil, "", 0, y + 0.088, size: cs, color: bright(accent),
                  animation: fadeIn, shapes: [], counter: clock)
            text("detail", detail, 0, y + 0.205, size: fit(detail, 0.037, c.safeWidth), color: soft,
                 animation: slideIn, secondary: true)
        default: break
        }
    }

    // MARK: Badges and alerts

    mutating func alert() {
        let label = value("text"), detail = value("detail")
        switch template {
        case .liveBadge:
            let size = fit(label, 0.039, c.safeWidth - 0.119)
            let width = min(c.safeWidth, max(0.137, w(label, size) + 0.119)), h = 0.078
            let x = L + width / 2, y = T + h / 2
            let ink = ink(on: second)
            var signal = dot(L + 0.039, y, 0.021, ink)
            signal.pulse(.opacity, every: 1.2, pattern: [(0, 1, .easeInOut), (0.6, 0.46, .easeInOut)], timing: timing)
            shapes("On air", [
                shape(.rectangle, x, y, width, h, fill: second, shadow: c.shadow(), in: .reveal, out: .reveal),
                shape(.ellipse, L + 0.039, y, 0.04, 0.04, stroke: ink.withAlpha(0.65), strokeWidth: 0.003,
                      in: .grow, out: .grow, delay: 0.17),
                signal,
                stripe(L + width - 0.01, y, 0.004, h * 0.55, accent, delay: 0.27),
            ], plates: 1)
            text("text", label, x + 0.019, y, size: size, color: ink, animation: popIn)

        case .chatBubble:
            // Measure again at the reduced size for a long message. It can use
            // the whole available width without squeezing the sender into it.
            let maxWidth = min(0.72, c.safeWidth - 0.1)
            let (wrapped, ms, mh) = paragraph(detail, size: 0.037, width: maxWidth, height: 0.39)
            let ns = fit(label, 0.031, maxWidth - 0.044)
            let width = min(c.safeWidth, max(0.31, w(label, ns) + 0.132, w(wrapped, ms) + 0.09))
            let header = label.isEmpty ? 0.0 : 0.056
            let h = 0.059 + header + mh
            let base = B - 0.085, top = base - h
            let x = L + width / 2, y = (base + top) / 2
            var layers = [
                shape(.roundedRectangle, x, y, width, h, corner: 0.14, fill: second, shadow: c.shadow(),
                      in: .slide(0, 0.06), out: .slide(0, 0.06)),
                shape(.polygon, L + 0.062, base + 0.005, 0.055, 0.044, fill: second, rotation: 180, sides: 3,
                      in: .grow, out: .grow, delay: 0.16),
                stripe(L + 0.024, y, 0.005, h - 0.049, accent, delay: 0.15),
            ]
            if !label.isEmpty { layers.append(dot(L + 0.057, top + 0.047, 0.016, accent, delay: 0.22)) }
            shapes("Chat message", layers, plates: 2)
            text("text", label, L + 0.079 + w(label, ns) / 2, top + 0.047, size: ns, color: lettering(accent, over: second),
                 animation: fadeIn)
            text("detail", wrapped, L + 0.05 + w(wrapped, ms) / 2, top + 0.028 + header + mh / 2,
                 size: ms, color: ink(on: second), animation: timing.title(.typewriter, .fade, in: 0.62), secondary: true)

        case .followerAlert:
            let ls = fit(label, 0.031, c.safeWidth - 0.21), ns = fit(detail, 0.052, c.safeWidth - 0.21)
            let width = min(c.safeWidth, max(0.52, w(label, ls) + 0.21, w(detail, ns) + 0.21))
            let h = 0.159, y = T + h / 2 + 0.01
            let x = -width / 2 + 0.075
            let motion = ShapeMotion.slide(0, -0.12)
            shapes("Follower alert", [
                shape(.rectangle, 0, y, width, h, fill: second, shadow: c.shadow(), in: motion, out: motion),
                stripe(0, y + h / 2 - 0.0035, width, 0.007, accent, delay: 0.08),
                shape(.ellipse, x, y - 0.004, 0.103, 0.103, stroke: accent, strokeWidth: 0.004,
                      in: .grow, out: .grow, delay: 0.14),
                shape(.star, x, y - 0.005, 0.077, 0.077, fill: accent, rotation: -12, innerRatio: 0.51,
                      in: .spin, out: .spin, delay: 0.21),
                dot(x + 0.053, y - 0.048, 0.012, bright(accent), delay: 0.38),
                dot(x - 0.044, y + 0.038, 0.013, bright(accent), delay: 0.44),
            ], plates: 1)
            let tx = x + 0.084
            text("text", label, tx + w(label, ls) / 2, y - (detail.isEmpty ? 0 : 0.036), size: ls,
                 color: lettering(accent, over: second), animation: fadeIn, secondary: true)
            text("detail", detail, tx + w(detail, ns) / 2, y + (label.isEmpty ? 0 : 0.017),
                 size: ns, color: ink(on: second), animation: bounceIn)
        default: break
        }
    }

    /// Retain explicit line breaks. Reduce the type before asking the renderer
    /// to wrap, so a paragraph cannot push its credit out of the picture.
    func paragraph(_ words: String, size: Double, width: Double, height: Double) -> (String, Double, Double) {
        guard !words.isEmpty else { return ("", size, 0) }
        var scale = size
        for _ in 0..<4 {
            let lines = TemplateCanvas.wrap(words, size: scale, maxWidth: width)
            let count = Double(TemplateCanvas.lineCount(lines))
            let font = min(fit(lines, scale, width), height / (count * 1.35))
            if font >= scale - 0.0001 {
                return (lines, font, min(height, font * count * 1.35))
            }
            scale = (scale + font) / 2
        }
        let lines = TemplateCanvas.wrap(words, size: scale, maxWidth: width)
        let count = Double(TemplateCanvas.lineCount(lines))
        let font = min(fit(lines, scale, width), height / (count * 1.35))
        return (lines, font, min(height, font * count * 1.35))
    }

    // MARK: Titles

    mutating func titleCard() {
        let title = value("text"), sub = value("detail")
        let mid = (T + B) / 2
        let width = min(c.safeWidth, 1.37)
        switch template {
        case .introTitle:
            // A small diamond opens the inscription. Fine rules travel out to
            // meet the ends of the headline, then the lighter line comes in.
            let ts = fit(title, 0.116, width - 0.06)
            let length = min(width, max(0.42, w(title, ts) + 0.06))
            let y = mid - (sub.isEmpty ? 0 : 0.038)
            let top = y - ts / 2 - 0.044
            let segment = (length - 0.088) / 2
            let shift = segment / 2 + 0.044
            let shade = dark.withAlpha(0.7)
            let ramp = GraphicGradient(colors: [shade.withAlpha(0), shade, shade.withAlpha(0)], angle: 90)
            shapes("Title ornament", [
                shape(.rectangle, 0, mid, c.halfW * 2, 0.64, gradient: ramp, inLength: 0.5, outLength: 0.4),
                shape(.rectangle, 0, top, 0.026, 0.026, stroke: accent, strokeWidth: 0.004,
                      rotation: 45, in: .spin, out: .spin),
                dot(0, top, 0.009, second, delay: 0.18),
                shape(.rectangle, -shift, top, segment, 0.003, fill: accent, rotation: 180, in: .reveal,
                      out: .reveal, delay: 0.17, inLength: 0.55),
                shape(.rectangle, shift, top, segment, 0.003, fill: accent, in: .reveal,
                      out: .reveal, delay: 0.17, inLength: 0.55),
            ], plates: 1)
            text("text", title, 0, y, size: ts, animation: timing.title(.scaleUp, .fade, in: 0.61, out: 0.42))
            text("detail", sub, 0, y + ts / 2 + 0.057, size: fit(sub, 0.045, width), color: bright(second),
                 animation: timing.title(.fade, .fade, in: 0.79, out: 0.38), secondary: true)

        case .introTitleBold:
            let ts = fit(title, 0.162, width - 0.12)
            let length = min(width, max(0.6, w(title, ts) + 0.12))
            let h = ts + 0.088, y = mid - (sub.isEmpty ? 0 : 0.043)
            let edge = length / 2 - 0.072
            var layers = [
                shape(.rectangle, 0, 0, 2 * c.halfW, 2 * c.halfH, fill: accent,
                      in: .open, out: .open, inLength: 0.24),
                shape(.rectangle, 0, y, length, h, fill: second, shadow: c.shadow(), in: .stretch,
                      out: .stretch, delay: 0.094),
            ]
            for side in [-1.0, 1.0] {
                for step in 0..<3 {
                    let x = side * (edge - Double(step) * 0.04)
                    layers.append(stripe(x, y - side * (h / 2 + 0.016), 0.022, 0.072, second,
                                         delay: 0.19 + Double(step) * 0.05, tilt: 23))
                }
            }
            shapes("Cut paper", layers, plates: 2)
            text("text", title, 0, y, size: ts, color: ink(on: second), animation: bounceIn,
                 outline: options.showBackground ? nil : dark)
            text("detail", sub, 0, y + h / 2 + 0.095, size: fit(sub, 0.045, width), color: ink(on: accent),
                 animation: slideIn, secondary: true)

        case .chapterHeader:
            let ts = fit(title, 0.091, width - 0.122)
            let ss = fit(sub, 0.034, width - 0.165)
            let left = L + 0.06
            let length = min(c.safeWidth, max(0.49, w(title, ts) + 0.122, w(sub, ss) + 0.165))
            let x = L + length / 2, h = sub.isEmpty ? 0.186 : 0.251
            let y = mid + (sub.isEmpty ? 0 : 0.034)
            var layers = [
                shape(.rectangle, x, mid, length, h, fill: second, shadow: c.shadow(), in: .reveal, out: .reveal),
                stripe(L + 0.006, mid, 0.012, h, accent, delay: 0.07),
                stripe(L + length - 0.014, mid + h / 2 - 0.014, 0.028, 0.028, accent, delay: 0.39),
            ]
            if !sub.isEmpty { layers.append(dot(left + 0.009, mid - 0.063, 0.014, accent, delay: 0.24)) }
            shapes("Chapter header", layers, plates: 1)
            text("detail", sub, left + 0.034 + w(sub, ss) / 2, mid - 0.063, size: ss, color: lettering(accent, over: second),
                 animation: timing.title(.typewriter, .fade, in: 0.48), secondary: true)
            text("text", title, left + w(title, ts) / 2, y, size: ts, color: ink(on: second), animation: slideIn)

        case .sectionDivider:
            let ts = fit(title, 0.068, width - 0.295)
            let gap = max(0.111, w(title, ts) / 2 + 0.044)
            let bar = min(0.255, max(0.045, width / 2 - gap - 0.03))
            var layers: [GraphicShape] = []
            for side in [-1.0, 1.0] {
                let x = side * (gap + bar / 2)
                let end = side * (gap + bar + 0.018)
                layers.append(stripe(x, mid - 0.008, bar, 0.0035, accent))
                layers.append(stripe(x, mid + 0.008, bar * 0.68, 0.0025, second, delay: 0.11))
                layers.append(shape(.rectangle, end, mid, 0.014, 0.014, fill: accent, rotation: 45,
                                    in: .spin, out: .spin, delay: 0.26))
            }
            shapes("Section rules", layers)
            text("text", title, 0, mid, size: ts, color: bright(second),
                 animation: timing.title(.scaleUp, .fade, in: 0.49), outline: dark)

        case .quoteCard:
            let length = min(width, 1.04)
            let (wrapped, size, qh) = paragraph(title, size: 0.055, width: length - 0.165, height: 0.4)
            let height = 0.165 + qh + (sub.isEmpty ? 0 : 0.076)
            let top = mid - height / 2, bottom = mid + height / 2
            let edge = length / 2
            var layers = [
                shape(.rectangle, 0, mid, length, height, fill: second, shadow: c.shadow(), in: .open, out: .open),
                stripe(-edge + 0.07, top + 0.0025, 0.14, 0.005, accent, delay: 0.13),
                stripe(edge - 0.07, bottom - 0.0025, 0.14, 0.005, accent, delay: 0.24),
            ]
            let ss = fit(sub, 0.036, length - 0.24)
            if !sub.isEmpty {
                let x = w(sub, ss) / 2 + 0.053
                layers.append(stripe(-x, bottom - 0.068, 0.048, 0.003, accent, delay: 0.22))
                layers.append(stripe(x, bottom - 0.068, 0.048, 0.003, accent, delay: 0.26))
            }
            shapes("Quote card", layers, plates: 1)
            text(nil, "“", 0, top + 0.089, size: 0.116, color: lettering(accent, over: second), animation: popIn)
            text("text", wrapped, 0, top + 0.114 + qh / 2, size: size, color: ink(on: second),
                 animation: timing.title(.fade, .fade, in: 0.64))
            text("detail", sub, 0, bottom - 0.068, size: ss, color: lettering(accent, over: second),
                 animation: timing.title(.fade, .fade, in: 0.72), secondary: true)
        default: break
        }
    }

    // MARK: Camera overlays

    mutating func camera() {
        let label = value("text")
        let tall = c.format == .portrait
        let cw = tall ? min(0.7, (B - T - 0.116) * 4 / 3) : (c.format == .square ? 0.433 : 0.534)
        let ch = cw * 3 / 4
        let right = template == .webcamNeon || template == .webcamCorners
        let cx = tall ? 0 : (right ? R - cw / 2 : L + cw / 2)
        let x1 = cx - cw / 2, x2 = cx + cw / 2
        let space = label.isEmpty ? 0 : (template == .webcamNamePlate ? 0.081 : 0.036)
        let top = tall || template == .webcamCorners ? T : B - ch - space
        let cy = top + ch / 2, bottom = top + ch
        let size = fit(label, 0.031, cw - 0.121)
        let width = min(cw, w(label, size) + 0.095)

        switch template {
        case .facecamFrame:
            // No fill inside the aperture. Index bars pick up the tally lamp.
            shapes("Facecam frame", [
                shape(.rectangle, cx, cy, cw, ch, stroke: second, strokeWidth: 0.012, shadow: c.shadow(),
                      in: .open, out: .open),
                stripe(cx, top, cw, 0.006, accent, delay: 0.15),
                stripe(x1, top + 0.042, 0.006, 0.088, accent, delay: 0.21),
                stripe(x2, bottom - 0.042, 0.006, 0.088, accent, delay: 0.24),
                stripe(x2 - 0.046, bottom, 0.096, 0.006, accent, delay: 0.3),
            ])
            if !label.isEmpty {
                let x = x1 + width / 2
                shapes("Tally", [
                    shape(.rectangle, x, bottom, width, 0.063, fill: second, in: .reveal, out: .reveal, delay: 0.12),
                    dot(x1 + 0.031, bottom, 0.019, accent, delay: 0.24),
                ], plates: 1)
                text("text", label, x + 0.012, bottom, size: size, color: ink(on: second), animation: popIn)
            }

        case .webcamNeon:
            let ramp = GraphicGradient(colors: [accent, second])
            shapes("Neon camera frame", [
                shape(.rectangle, cx, cy, cw, ch, stroke: accent, strokeWidth: 0.006,
                      shadow: c.glow(accent.withAlpha(0.72), radius: 0.016), in: .stretch, out: .stretch),
                shape(.rectangle, cx, cy, cw - 0.026, ch - 0.026, stroke: second, strokeWidth: 0.003,
                      shadow: c.glow(second, radius: 0.01), in: .open, out: .open, delay: 0.11),
                shape(.rectangle, cx, top, cw, 0.01, gradient: ramp, in: .reveal, out: .reveal, delay: 0.2),
                shape(.rectangle, cx, bottom, cw, 0.01, gradient: ramp, rotation: 180,
                      in: .reveal, out: .reveal, delay: 0.26),
            ])
            if !label.isEmpty {
                group(label, field: "text", label, cx, bottom, size: size, color: bright(accent), animation: fadeIn,
                      shapes: [shape(.rectangle, 0, 0, width, 0.067, fill: dark, stroke: second, strokeWidth: 0.003,
                                     in: .stretch, out: .stretch, delay: 0.2)], plates: 1)
            }

        case .webcamCorners:
            // Four independently timed viewfinder brackets, open between corners.
            let arm = min(0.076, cw * 0.16)
            var list: [GraphicShape] = []
            for (i, p) in [(x1, top, 1.0, 1.0), (x2, top, -1.0, 1.0),
                           (x2, bottom, -1.0, -1.0), (x1, bottom, 1.0, -1.0)].enumerated() {
                let (x, y, sx, sy) = p
                let delay = Double(i) * 0.058
                list.append(stripe(x + sx * arm / 2, y, arm + 0.01, 0.009, accent, delay: delay))
                list.append(stripe(x, y + sy * arm / 2, 0.01, arm, accent, delay: delay + 0.07))
                list.append(dot(x + sx * (arm + 0.028), y, 0.011, accent, delay: delay + 0.14))
            }
            shapes("Viewfinder", list)
            if !label.isEmpty {
                group(label, field: "text", label, cx, bottom + 0.047, size: size, color: ink(on: second),
                      animation: slideIn, shapes: [
                        shape(.rectangle, 0, 0, width, 0.064, fill: second, in: .open, out: .open),
                        stripe(-width / 2 + 0.009, 0, 0.005, 0.041, accent, delay: 0.17),
                        stripe(width / 2 - 0.009, 0, 0.005, 0.041, accent, delay: 0.22),
                      ], plates: 1)
            }

        default:
            shapes("Studio frame", [
                shape(.rectangle, cx, cy, cw, ch, stroke: second, strokeWidth: 0.012,
                      shadow: c.shadow(), in: .reveal, out: .reveal),
                stripe(x1 + cw * 0.17, top, cw * 0.34, 0.009, accent, delay: 0.12),
                stripe(x2 - cw * 0.17, bottom, cw * 0.34, 0.009, accent, delay: 0.21),
            ])
            if !label.isEmpty {
                group(label, field: "text", label, cx, bottom + 0.041, size: fit(label, 0.037, cw - 0.112),
                      color: ink(on: accent), animation: slideIn, shapes: [
                        shape(.rectangle, 0, 0, cw, 0.082, fill: accent, in: .reveal, out: .reveal, delay: 0.14),
                        stripe(-cw / 2 + 0.028, 0, 0.008, 0.048, second, delay: 0.26, tilt: 15),
                        stripe(cw / 2 - 0.028, 0, 0.008, 0.048, second, delay: 0.3, tilt: 15),
                      ], plates: 1)
            }
        }
    }

    /// Keep a full 16:9 video opening above each caption. Stack the two slots
    /// on a phone, shrinking them together on shorter portrait canvases.
    mutating func endScreen() {
        let title = value("text"), button = value("detail")
        let tall = c.format == .portrait
        let header = title.isEmpty ? 0.02 : 0.138
        let footer = button.isEmpty ? 0.02 : 0.154
        let top = T + header, base = B - footer
        let rowHeight = (base - top) / (tall ? 2 : 1)
        let available = tall ? c.safeWidth : min(0.7, (c.safeWidth - 0.055) / 2)
        let width = min(available, max(0.17, rowHeight - 0.096) * 16 / 9)
        let height = width * 9 / 16
        let ramp = GraphicGradient(colors: [second, second.mixed(with: accent, amount: 0.17)], angle: 54)
        var layers = [shape(.rectangle, 0, 0, 2 * c.halfW, 2 * c.halfH, gradient: ramp,
                            inLength: 0.55, outLength: 0.47)]
        var fields: [(String, Double, Double)] = []
        for (i, id) in ["video1", "video2"].enumerated() {
            let sign = i == 0 ? -1.0 : 1.0
            let x = tall ? 0 : sign * (width + 0.055) / 2
            let center = tall ? top + rowHeight * (Double(i) + 0.5) : (base + top) / 2
            let y = center - 0.029
            let delay = 0.1 + Double(i) * 0.12
            let color = ink(on: second)
            layers.append(shape(.rectangle, x, y, width, height, fill: options.showBackground ? dark : nil,
                                stroke: color.withAlpha(0.45), strokeWidth: 0.003, in: .open, out: .open, delay: delay))
            layers.append(stripe(x, y + height / 2, width, 0.005, accent, delay: delay + 0.11))
            let left = x - width / 2
            layers.append(dot(left + 0.011, y + height / 2 + 0.039, 0.015, accent, delay: delay + 0.21))
            fields.append((id, left + 0.038, y + height / 2 + 0.039))
        }
        shapes("End screen", layers, plates: 1)
        text("text", title, 0, T + 0.061, size: fit(title, 0.073, c.safeWidth), color: ink(on: second), animation: slideIn)
        for (id, x, y) in fields {
            let label = value(id)
            let size = fit(label, 0.036, width - 0.058)
            text(id, label, x + w(label, size) / 2, y, size: size, color: ink(on: second),
                 animation: timing.title(.fade, .fade, in: 0.55), secondary: true)
        }
        if !button.isEmpty {
            let size = fit(button, 0.038, c.safeWidth - 0.127)
            let bw = min(c.safeWidth, max(0.26, w(button, size) + 0.127))
            group(button, field: "detail", button, 0, B - 0.063, size: size, color: ink(on: accent),
                  animation: popIn, shapes: [
                    shape(.roundedRectangle, 0, 0, bw, 0.101, corner: 0.5, fill: accent, shadow: c.shadow(),
                          in: .stretch, out: .stretch, delay: 0.19),
                    dot(-bw / 2 + 0.041, 0, 0.011, ink(on: accent), delay: 0.31),
                    dot(bw / 2 - 0.041, 0, 0.011, ink(on: accent), delay: 0.38),
                  ], plates: 1)
        }
    }

    // MARK: Callouts

    mutating func callout() {
        let label = value("text")
        let mid = (T + B) / 2
        let size = fit(label, 0.043, min(c.safeWidth - 0.15, 0.57))
        let length = min(c.safeWidth - 0.04, max(0.179, w(label, size) + 0.11))
        switch template {
        case .arrowCallout:
            let x = inside(c.format == .landscape ? -0.412 : -0.221, length)
            let y = mid - 0.205
            let from = (x + length * 0.11, y + 0.047), to = (0.127, mid + 0.086)
            let dx = to.0 - from.0, dy = to.1 - from.1
            var arrow = c.shape(.arrow, (from.0 + to.0) / 2, (from.1 + to.1) / 2, hypot(dx, dy), 0,
                                stroke: accent, strokeWidth: 0.012, shadow: c.shadow(),
                                rotation: atan2(dy, dx) * 180 / Double.pi, arrowHead: 0.19)
            arrow.animate(in: .reveal, out: .reveal, delay: 0.19, timing: timing, canvas: c)
            shapes("Pointer", [arrow, dot(from.0, from.1, 0.029, accent, delay: 0.11)])
            if !label.isEmpty {
                group(label, field: "text", label, x, y, size: size, color: ink(on: second), animation: popIn,
                      shapes: [
                        shape(.rectangle, 0, 0, length, 0.094, fill: second, shadow: c.shadow(), in: .grow, out: .grow),
                        stripe(-length / 2 + 0.007, 0, 0.014, 0.094, accent, delay: 0.1),
                      ], plates: 1)
            }

        case .circleCallout:
            let d = 0.324, x = 0.0, y = mid + 0.046
            var rings = [
                shape(.ellipse, x, y, d, d, stroke: accent, strokeWidth: 0.008, shadow: c.shadow(),
                      in: .grow, out: .grow),
                shape(.ellipse, x, y, d + 0.033, d + 0.033, stroke: accent.withAlpha(0.5), strokeWidth: 0.003,
                      in: .grow, out: .grow, delay: 0.09),
            ]
            for side in [-1.0, 1.0] {
                rings.append(stripe(x + side * 0.176, y, 0.064, 0.005, accent, delay: 0.22))
                rings.append(stripe(x, y + side * 0.176, 0.005, 0.064, accent, delay: 0.26))
            }
            shapes("Focus", rings)
            if !label.isEmpty {
                group(label, field: "text", label, x, y - 0.253, size: size, color: ink(on: second),
                      animation: slideIn, shapes: [
                        shape(.roundedRectangle, 0, 0, length, 0.09, corner: 0.5, fill: second, stroke: accent,
                              strokeWidth: 0.004, in: .stretch, out: .stretch, delay: 0.09),
                      ], plates: 1)
            }

        case .emojiReaction:
            let caption = value("detail")
            let d = 0.33, x = R - 0.231, y = mid - (caption.isEmpty ? 0 : 0.052)
            let es = fit(label, 0.167, d * 0.74)
            let cs = fit(caption, 0.041, min(c.safeWidth, 0.48))
            var layers = [
                shape(.star, x, y, d, d, fill: second, stroke: accent, strokeWidth: 0.007, shadow: c.shadow(),
                      sides: 12, innerRatio: 0.82, in: .spin, out: .spin),
            ]
            for i in 0..<3 {
                let rad = Double(i * 120 + 21) * Double.pi / 180
                let xx = x + 0.205 * cos(rad), yy = y + 0.205 * sin(rad)
                layers.append(shape(.star, xx, yy, 0.046, 0.046, fill: accent, sides: 4, innerRatio: 0.29,
                                    in: .spin, out: .spin, delay: 0.13 + Double(i) * 0.062))
            }
            shapes("Reaction", layers, plates: 1)
            text("text", label, inside(x, w(label, es)), y, size: es, animation: bounceIn, outline: dark)
            text("detail", caption, inside(x, w(caption, cs)), y + 0.251, size: cs,
                 animation: timing.title(.scaleUp, .fade), outline: dark)
        default: break
        }
    }
}
