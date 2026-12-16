import CoreImage
import CoreText
import EditorCore
import UIKit

/// Draws titles and captions as pictures the size of the frame. The movement itself is worked out in the core
/// (`TitleContent.layout`); here it is drawn.
///
/// Three steps, each kept while it is used, so a title that isn't moving costs almost nothing per frame:
/// - the layout: where every word sits, as glyph outlines (per text, font, size and frame size);
/// - the pictures: the box behind the text, and the words in their colours with their outline, over the box that
///   glides behind the word being said (per look and per word state, so only word-by-word animation, a highlight
///   crossfading or the box gliding draws again, and only while it moves);
/// - the whole title's fade, scale and slide, and its shadow, are done by Core Image on the graphics chip.
final class TitleRenderer {
    static let shared = TitleRenderer()

    private final class Picture {
        let image: CIImage
        init(_ image: CIImage) { self.image = image }
    }

    /// A phrase holds for many frames between word onsets. Its end fade
    /// applies to the result, so it can share the same immutable graph.
    private final class InkKey: NSObject {
        let title: TitleContent
        let size: CGSize
        let words: [TitleWordState]
        let box: TitleHighlightBox?
        let layout: UUID?

        init(_ title: TitleContent, size: CGSize, words: [TitleWordState], box: TitleHighlightBox? = nil, layout: UUID? = nil) {
            self.title = title
            self.size = size
            self.words = words
            self.box = box
            self.layout = layout
        }

        override var hash: Int { title.text.hashValue ^ words.hashValue }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? InkKey else { return false }
            return layout == other.layout && size == other.size && words == other.words && box == other.box && title == other.title
        }
    }

    // NSCache is safe from several threads (the preview's and the export's compositors).
    private let layouts = NSCache<NSString, TitleLayout>()
    private let pictures = NSCache<NSObject, Picture>()

    init() {
        layouts.countLimit = 64
        pictures.totalCostLimit = CacheBudget.device.titles
    }

    /// Forgets every drawn title (a memory warning); they are drawn again when shown.
    func clear() {
        layouts.removeAllObjects()
        pictures.removeAllObjects()
    }

    /// Static captions have no visible word clock. Reuse the immutable image graph
    /// before tokenising and animating their words. Animated titles and counters
    /// keep the individual raster caches so they can reuse just the parts at rest.
    func image(_ content: TitleContent, size: CGSize, preview: Bool, makeState: () -> TitleFrameState) -> CIImage? {
        let key = preview ? TitlePreviewKey(content, size: size) : nil
        if let key, let made = pictures.object(forKey: key) { return made.image }
        return draw(content, size: size, state: makeState(), key: key)
    }

    /// The title as drawn at one moment, the size of the frame.
    func image(_ content: TitleContent, size: CGSize, state: TitleFrameState) -> CIImage? {
        draw(content, size: size, state: state, key: nil)
    }

    private func draw(_ content: TitleContent, size: CGSize, state: TitleFrameState, key: TitlePreviewKey?) -> CIImage? {
        guard size.width >= 1, size.height >= 1 else { return nil }
        if GameDialogue.matches(content), state.opacity > 0.001, state.scale == 1,
           state.offsetX == 0, state.offsetY == 0, state.blur == 0, state.box == nil,
           content.backgroundStyle == .none || content.background.alpha == 0 {
            let key = InkKey(content, size: size, words: state.words)
            if let cached = pictures.object(forKey: key) {
                return Self.faded(cached.image, opacity: state.opacity)
            }
            let frame = CGRect(origin: .zero, size: size)
            let clear = CIImage(color: .clear).cropped(to: frame)
            let layout = self.layout(content, size: size)
            guard let letters = words(content, layout: layout, state: state.forDrawing(content),
                                      size: size, cache: false) else { return clear }
            let result = letters.composited(over: clear).cropped(to: frame)
            let bytes = Int(letters.extent.width * letters.extent.height) * 8
                + content.text.utf8.count + content.words.count * MemoryLayout<TitleWord>.stride
                + state.words.count * MemoryLayout<TitleWordState>.stride
            if bytes <= pictures.totalCostLimit {
                pictures.setObject(Picture(result), forKey: key, cost: bytes)
            }
            return Self.faded(result, opacity: state.opacity)
        }
        // Only what this look draws, with blends in fine steps: the same picture is used again while nothing
        // visible changes.
        let state = state.forDrawing(content)
        let frame = CGRect(origin: .zero, size: size)
        let clear = CIImage(color: .clear).cropped(to: frame)
        let layout = self.layout(content, size: size)
        guard !layout.pieces.isEmpty, state.opacity > 0.001, state.scale > 0.001 else { return clear }
        let fontSize = layout.fontSize

        // Very large text can fit one cached bitmap without room for the
        // combined graph. Keep using separate pieces on those canvases.
        let bounds = layout.textBounds.insetBy(dx: -2 * fontSize, dy: -2 * fontSize)
        let key = bounds.width * bounds.height * 16 <= CGFloat(pictures.totalCostLimit) ? key : nil
        var picture = clear
        let back = background(content, layout: layout, size: size, cache: key == nil)
        if let back { picture = back.composited(over: picture) }
        let letters = words(content, layout: layout, state: state, size: size, cache: key == nil)
        if let words = letters {
            if !layout.dialogue, content.extrude == nil, content.glow == nil, let shadow = content.shadow, shadow.alpha > 0 {
                picture = TitleRenderer.shadow(of: words, shadow, radius: content.shadowRadius * fontSize,
                                               offset: CGSize(width: content.shadowOffsetX * fontSize,
                                                              height: content.shadowOffsetY * fontSize))
                    .composited(over: picture)
            }
            picture = words.composited(over: picture)
        }

        // The whole title: scale around its middle, then slide (the editor's y points down, Core Image's up).
        if !state.isWholeAtRest {
            let middle = CGPoint(x: layout.block.midX, y: size.height - layout.block.midY)
            var m = CGAffineTransform(translationX: -middle.x, y: -middle.y)
            m = m.concatenating(CGAffineTransform(scaleX: state.scale, y: state.scale))
            m = m.concatenating(CGAffineTransform(translationX: middle.x + state.offsetX * fontSize,
                                                  y: middle.y - state.offsetY * fontSize))
            if state.blur > 0 {
                // Blur the whole composition, including its box, around the
                // same centre as the scale. Reuse the cached bitmaps.
                let ink = layout.textBounds
                let span = CGRect(x: 0, y: 0, width: ink.width + 2 * abs(ink.midX - layout.block.midX),
                                  height: ink.height + 2 * abs(ink.midY - layout.block.midY))
                let d = DialogueBounds.shutter(blur: state.blur, extent: span, height: fontSize)
                picture = Self.expose(picture, around: middle, spread: d)
            }
            picture = picture.transformed(by: m)
            picture = Self.faded(picture, opacity: state.opacity)
        }
        // Always exactly the frame: the compositor fits a picture's extent into the frame.
        let result = picture.composited(over: clear).cropped(to: frame)
        if let key, let letters {
            // Only the two tight glyph/background bitmaps back this lazy graph.
            // Charge them once to the existing title budget, not a full canvas.
            let pixels = [letters, back].compactMap { $0 }.reduce(0) {
                $0 + Int($1.extent.width * $1.extent.height)
            }
            let metadata = content.text.utf8.count + content.words.count * MemoryLayout<TitleWord>.stride
            pictures.setObject(Picture(result), forKey: key, cost: pixels * 8 + metadata)
        }
        return result
    }

    private static func expose(_ image: CIImage, around center: CGPoint, spread: CGFloat) -> CIImage {
        func sample(_ scale: CGFloat) -> CIImage {
            image.transformed(by: CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                                    tx: center.x * (1 - scale), ty: center.y * (1 - scale)))
        }
        let pair = sample(1 - spread).applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: sample(1 + spread), kCIInputTimeKey: 0.5,
        ])
        return pair.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: image, kCIInputTimeKey: 1.0 / 3,
        ])
    }

    private static func faded(_ image: CIImage, opacity: Double) -> CIImage {
        guard opacity < 1 else { return image }
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(opacity)),
        ])
    }

    // MARK: Layout

    private func layout(_ content: TitleContent, size: CGSize) -> TitleLayout {
        let text = content.displayText
        let key = "\(GameDialogue.matches(content))|\(text.utf8.count):\(text)|\(content.fontName)|\(content.size)|\(content.alignment.rawValue)|\(size.width)x\(size.height)" as NSString
        if let made = layouts.object(forKey: key) { return made }
        let made = TitleLayout(content, size: size)
        layouts.setObject(made, forKey: key)
        return made
    }

    // MARK: Pictures

    /// The box (or pills) behind the text, nil when there is none.
    private func background(_ content: TitleContent, layout: TitleLayout, size: CGSize, cache: Bool) -> CIImage? {
        guard content.backgroundStyle != .none, content.background.alpha > 0 else { return nil }
        let key = "back|\(content.background.hashValue)|\(content.backgroundStyle.rawValue)|\(layout.id)" as NSString
        if cache, let made = pictures.object(forKey: key) { return made.image }
        let f = layout.fontSize
        let shapes: [UIBezierPath]
        switch content.backgroundStyle {
        case .none:
            return nil
        case .box:
            let pad = f * 0.3
            shapes = [UIBezierPath(roundedRect: layout.textBounds.insetBy(dx: -pad, dy: -pad), cornerRadius: pad)]
        case .pill:
            shapes = layout.lines.map { line in
                let r = line.insetBy(dx: -f * 0.45, dy: -f * 0.15)
                return UIBezierPath(roundedRect: r, cornerRadius: r.height / 2)
            }
        }
        let region = shapes.reduce(CGRect.null) { $0.union($1.bounds) }.integral
        guard let image = TitleRenderer.raster(region, in: size, draw: { _ in
            UIColor(content.background).setFill()
            for shape in shapes { shape.fill() }
        }) else { return nil }
        if cache { pictures.setObject(Picture(image), forKey: key, cost: Int(region.width * region.height) * 4) }
        return image
    }

    /// The words in their colours and outline, each moved as its state says.
    private func words(_ content: TitleContent, layout: TitleLayout, state: TitleFrameState, size: CGSize, cache: Bool) -> CIImage? {
        let key = cache ? InkKey(content, size: size, words: state.words, box: state.box, layout: layout.id) : nil
        if let key, let made = pictures.object(forKey: key) { return made.image }

        let legacy = layout.dialogue && content.animation.inStyle == .wordPop
        let dialogue = DialogueDrawing(content, layout: layout, state: state)
        let decorate = dialogue == nil && (layout.dialogue || content.extrude != nil || content.glow != nil)
        let f = layout.fontSize
        let outline = content.outline.flatMap { $0.alpha > 0 && content.outlineWidth > 0 ? $0 : nil }
        let lineWidth = outline == nil ? 0 : CGFloat(content.outlineWidth) * f * 2
        let bounds: CGRect
        if layout.dialogue, state.box == nil,
           state.words.allSatisfy({ $0.rotation == 0 && $0.offsetX == 0 && $0.offsetY == 0 }) {
            bounds = DialogueBounds.raster(ink: layout.dialogueInk, words: layout.wordRects,
                                            states: state.words, height: f, legacy: legacy,
                                            padding: dialogue?.padding ?? 0.65)
        } else {
            // Room around the words for their outline, the highlight box and their movement.
            let biggest = state.words.map(\.scale).max() ?? 1
            let turn = state.words.map { abs($0.rotation) }.max() ?? 0
            let shift = state.words.map { max(abs($0.offsetX), abs($0.offsetY)) }.max() ?? 0
            let widest = layout.wordRects.map(\.width).max() ?? 0
            let room = lineWidth + f * (0.4 + CGFloat(shift)) + max(0, CGFloat(biggest) - 1) * max(widest, f) / 2
                + widest * CGFloat(sin(min(turn, 90) * .pi / 180)) / 2
            bounds = layout.textBounds.insetBy(dx: -room, dy: -room).integral
        }
        let region = bounds
            .intersection(CGRect(origin: .zero, size: size).insetBy(dx: -f * 2, dy: -f * 2))
        guard !region.isNull, region.width >= 1, region.height >= 1 else { return nil }

        let bitmap = TitleRenderer.raster(region, in: size) { cg in
            cg.setLineJoin(.round)
            cg.setLineCap(.round)
            if !decorate, let box = state.box, let back = content.highlightBackground, back.alpha > 0 {
                TitleRenderer.drawBox(box, back, layout: layout, state: state, in: cg)
            }
            for (w, rect) in layout.wordRects.enumerated() {
                let ws = w < state.words.count ? state.words[w] : TitleWordState()
                guard !rect.isNull, ws.opacity > 0.001, ws.scale > 0.001,
                      ws.visibleCharacters != 0 || ws.nextCharacterOpacity > 0.001 else { continue }
                cg.saveGState()
                cg.setAlpha(CGFloat(min(ws.opacity, 1)))
                // Around the word's middle: offset, turn (clockwise, as y points down here) and scale.
                cg.translateBy(x: rect.midX + CGFloat(ws.offsetX) * f, y: rect.midY + CGFloat(ws.offsetY) * f)
                cg.rotate(by: CGFloat(ws.rotation) * .pi / 180)
                cg.scaleBy(x: CGFloat(ws.scale), y: CGFloat(ws.scale))
                cg.translateBy(x: -rect.midX, y: -rect.midY)
                // Only a fading word needs its outline and fill composited
                // together. Avoid a full bitmap layer per settled word at 4K.
                if ws.opacity < 1 { cg.beginTransparencyLayer(auxiliaryInfo: nil) }
                // Its colour, blended towards the highlight colour as much as it is highlighted (a crossfade).
                var color = content.color
                if ws.emphasis, let e = content.emphasisColor { color = e }
                if let h = content.highlight, ws.highlight > 0 { color = color.mixed(with: h, amount: ws.highlight) }
                let pieces = layout.pieces[layout.pieceRanges[w]]
                func face() {
                    for piece in pieces {
                        TitleRenderer.draw(piece, visible: ws.visibleCharacters, next: ws.nextCharacterOpacity, in: cg,
                                           fill: color, outline: outline, lineWidth: lineWidth)
                    }
                }
                if legacy || ws.blur > 0 {
                    let ink = layout.dialogue ? layout.dialogueInk[w] : rect
                    DialogueDrawing.expose(in: cg, rect: rect, ink: ink, height: f,
                                           scale: ws.scale, blur: legacy ? nil : ws.blur,
                                           padding: dialogue?.padding ?? 0.65) {
                        dialogue?.paint(in: cg, pieces: pieces, lineWidth: lineWidth)
                        face()
                    }
                } else {
                    dialogue?.paint(in: cg, pieces: pieces, lineWidth: lineWidth)
                    face()
                }
                if ws.opacity < 1 { cg.endTransparencyLayer() }
                cg.restoreGState()
            }
        }
        guard let bitmap else { return nil }
        var image = bitmap
        var bytes = Int(region.width * region.height) * 4
        if decorate {
            image = Self.decorated(bitmap, content, height: f, legacy: legacy)
            if let box = state.box, let back = content.highlightBackground, back.alpha > 0,
               let pill = Self.raster(region, in: size, draw: { cg in
                   Self.drawBox(box, back, layout: layout, state: state, in: cg)
               }) {
                image = image.composited(over: pill)
                bytes *= 2
            }
        }
        if let key {
            let metadata = content.text.utf8.count + content.words.count * MemoryLayout<TitleWord>.stride
                + state.words.count * MemoryLayout<TitleWordState>.stride
            pictures.setObject(Picture(image), forKey: key, cost: bytes + metadata)
        }
        return image
    }

    /// Use exactly the visible ink for every copy. The box behind the
    /// current word and unrevealed characters never become outlines.
    private static func decorated(_ words: CIImage, _ title: TitleContent, height f: CGFloat, legacy: Bool) -> CIImage {
        var image = words
        func behind(_ color: RGBA?, radius: Double, x: Double = 0, y: Double = 0) {
            guard let color, color.alpha > 0 else { return }
            let layer = shadow(of: words, color, radius: radius * f,
                               offset: CGSize(width: x * f, height: y * f))
            image = image.composited(over: layer)
        }
        if legacy {
            behind(title.shadow, radius: 0, x: 0.05, y: 0.05)
            if title.glow == nil, GameDialogue.glows(title), let c = title.outline {
                behind(RGBA(c.red, c.green, c.blue, 0.75), radius: 0.18)
            }
        } else {
            behind(title.extrude, radius: 0, x: title.extrudeOffsetX, y: title.extrudeOffsetY)
        }
        behind(title.glow, radius: title.glowRadius)
        if legacy {
            behind(RGBA(0, 0, 0, 0.5), radius: 0.10, x: 0.05, y: 0.09)
        } else {
            behind(title.shadow, radius: title.shadowRadius, x: title.shadowOffsetX, y: title.shadowOffsetY)
        }
        return image
    }

    /// Where the box behind a word sits, as the word is moved (its offset, size and turn), and how strongly it shows.
    private struct BoxPlace {
        var center: CGPoint, size: CGSize, rotation: CGFloat, alpha: CGFloat, corner: CGFloat

        func mixed(with other: BoxPlace, _ t: CGFloat) -> BoxPlace {
            func m(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * t }
            return BoxPlace(center: CGPoint(x: m(center.x, other.center.x), y: m(center.y, other.center.y)),
                            size: CGSize(width: m(size.width, other.size.width), height: m(size.height, other.size.height)),
                            rotation: m(rotation, other.rotation), alpha: m(alpha, other.alpha),
                            corner: m(corner, other.corner))
        }
    }

    private static func boxPlace(_ w: Int, layout: TitleLayout, state: TitleFrameState) -> BoxPlace? {
        guard w >= 0, w < layout.wordRects.count, !layout.wordRects[w].isNull else { return nil }
        let f = layout.fontSize
        let ws = w < state.words.count ? state.words[w] : TitleWordState()
        let r = layout.wordRects[w].insetBy(dx: -f * 0.18, dy: -f * 0.08)
        let scale = CGFloat(max(ws.scale, 0))
        // A word still being typed shows its box as its first letter comes.
        let shows = ws.visibleCharacters == 0 ? ws.opacity * ws.nextCharacterOpacity : ws.opacity
        return BoxPlace(center: CGPoint(x: r.midX + CGFloat(ws.offsetX) * f, y: r.midY + CGFloat(ws.offsetY) * f),
                        size: CGSize(width: r.width * scale, height: r.height * scale),
                        rotation: CGFloat(ws.rotation) * .pi / 180, alpha: CGFloat(min(max(shows, 0), 1)),
                        corner: f * 0.18 * scale)
    }

    /// The box behind the word being said: sliding from the word before along a line, fading from one to the other
    /// across a line break, or growing in on the first word.
    private static func drawBox(_ box: TitleHighlightBox, _ color: RGBA, layout: TitleLayout, state: TitleFrameState,
                                in cg: CGContext) {
        guard let to = boxPlace(box.to, layout: layout, state: state) else { return }
        let p = CGFloat(min(max(box.progress, 0), 1))
        var places: [BoxPlace] = []
        if let f = box.from, let from = boxPlace(f, layout: layout, state: state) {
            let a = layout.wordRects[f], b = layout.wordRects[box.to]
            if abs(a.midY - b.midY) < max(a.height, b.height) / 2 {
                places = [from.mixed(with: to, p)]
            } else {
                var out = from; out.alpha *= 1 - p
                var into = to; into.alpha *= p
                places = [out, into]
            }
        } else {
            var grown = to
            grown.size = CGSize(width: to.size.width * (0.7 + 0.3 * p), height: to.size.height * (0.7 + 0.3 * p))
            grown.corner *= 0.7 + 0.3 * p
            grown.alpha *= p
            places = [grown]
        }
        for place in places where place.alpha > 0.001 && place.size.width > 0.5 && place.size.height > 0.5 {
            cg.saveGState()
            cg.setAlpha(place.alpha)
            cg.translateBy(x: place.center.x, y: place.center.y)
            cg.rotate(by: place.rotation)
            let r = CGRect(x: -place.size.width / 2, y: -place.size.height / 2,
                           width: place.size.width, height: place.size.height)
            UIColor(color).setFill()
            UIBezierPath(roundedRect: r, cornerRadius: min(place.corner, r.height / 2)).fill()
            cg.restoreGState()
        }
    }

    /// One piece of a word: the characters `visible` says (all when nil), and the one after them at `next`'s
    /// strength (typewriter: each letter fades in).
    private static func draw(_ piece: TitleLayout.Piece, visible: Int?, next: Double, in cg: CGContext, fill: RGBA,
                             outline: RGBA?, lineWidth: CGFloat) {
        var shown = piece.characterCount
        var fading: Int?
        if let visible {
            let local = visible - piece.characterOffset
            shown = min(max(local, 0), piece.characterCount)
            if next > 0.001, local >= 0, local < piece.characterCount { fading = local }
        }
        if piece.glyphs == nil, let k = fading {
            // Letters drawn by Core Text come whole: the fading one shows from halfway.
            if next >= 0.5 { shown = k + 1 }
            fading = nil
        }
        if shown > 0 {
            draw(piece, characters: 0..<shown, in: cg, fill: fill, outline: outline, lineWidth: lineWidth)
        }
        if let k = fading {
            cg.saveGState()
            cg.setAlpha(CGFloat(min(next, 1)))
            cg.beginTransparencyLayer(auxiliaryInfo: nil)
            draw(piece, characters: k..<(k + 1), in: cg, fill: fill, outline: outline, lineWidth: lineWidth)
            cg.endTransparencyLayer()
            cg.restoreGState()
        }
    }

    /// Some characters of a piece: their outline first (half of it is then covered by the fill, so it doesn't eat
    /// into the letters), then the fill.
    private static func draw(_ piece: TitleLayout.Piece, characters: Range<Int>, in cg: CGContext, fill: RGBA,
                             outline: RGBA?, lineWidth: CGFloat) {
        let all = characters.lowerBound == 0 && characters.upperBound >= piece.characterCount
        guard let glyphs = piece.glyphs else {
            // Core Text paints colour emoji. The neighbouring letters still
            // have paths, so keep their outline even in a word like “GO🔥”.
            let text = all ? piece.text : String(piece.text.prefix(characters.upperBound))
            let line = CTLineCreateWithAttributedString(TitleLayout.attributed(text, font: piece.font))
            cg.saveGState()
            cg.setFillColor(UIColor(fill).cgColor)
            cg.translateBy(x: piece.origin.x, y: piece.origin.y)
            if all, let outline, lineWidth > 0, !piece.path.isEmpty {
                cg.addPath(piece.path)
                cg.setLineWidth(lineWidth)
                cg.setStrokeColor(UIColor(outline).cgColor)
                cg.strokePath()
            }
            cg.scaleBy(x: 1, y: -1)
            cg.textMatrix = .identity
            cg.textPosition = .zero
            CTLineDraw(line, cg)
            cg.restoreGState()
            return
        }
        let path: CGPath
        if all {
            path = piece.path
        } else {
            // Glyphs by where their character starts, in UTF-16 units.
            let from = String(piece.text.prefix(characters.lowerBound)).utf16.count
            let to = characters.upperBound >= piece.characterCount
                ? Int.max : String(piece.text.prefix(characters.upperBound)).utf16.count
            let partial = CGMutablePath()
            for g in glyphs where g.offset >= from && g.offset < to { partial.addPath(g.path) }
            path = partial
        }
        cg.saveGState()
        cg.translateBy(x: piece.origin.x, y: piece.origin.y)
        if let outline, lineWidth > 0 {
            cg.addPath(path)
            cg.setLineWidth(lineWidth)
            cg.setStrokeColor(UIColor(outline).cgColor)
            cg.strokePath()
        }
        cg.addPath(path)
        cg.setFillColor(UIColor(fill).cgColor)
        cg.fillPath()
        cg.restoreGState()
    }

    /// Draws into a picture covering `region` of the frame (editor coordinates, y down) and places it there in
    /// Core Image's coordinates (y up).
    private static func raster(_ region: CGRect, in size: CGSize, draw: (CGContext) -> Void) -> CIImage? {
        guard region.width >= 1, region.height >= 1 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: region.size, format: format).image { context in
            let cg = context.cgContext
            cg.translateBy(x: -region.minX, y: -region.minY)
            draw(cg)
        }
        guard let cg = image.cgImage else { return nil }
        return CIImage(cgImage: cg).transformed(by: CGAffineTransform(translationX: region.minX,
                                                                      y: size.height - region.maxY))
    }

    /// The words' shape in the shadow's colour, softened and moved (right and down by `offset`).
    private static func shadow(of words: CIImage, _ color: RGBA, radius: Double, offset: CGSize) -> CIImage {
        // Resolve the same display colour as the UIKit glyphs, including
        // when the compositor uses an extended linear working space.
        var out = CIImage(color: CIColor(cgColor: UIColor(color).cgColor)).cropped(to: words.extent)
            .applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: words])
        let extent = words.extent
        if radius > 0.5 {
            out = out.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius / 2])
                .cropped(to: extent.insetBy(dx: -CGFloat(radius) * 1.5, dy: -CGFloat(radius) * 1.5))
        }
        return out.transformed(by: CGAffineTransform(translationX: offset.width, y: -offset.height))
    }
}

/// Where every word of a title sits in the frame (editor coordinates: y down), with its letters as outlines.
final class TitleLayout {
    struct Glyph {
        let path: CGPath
        /// Where its character starts in the piece's text, in UTF-16 units.
        let offset: Int
    }

    /// A word, or the part of it on one line (a word too long for a line is cut over several).
    struct Piece {
        let word: Int
        let text: String
        let font: CTFont
        /// The start of its baseline.
        let origin: CGPoint
        /// Its box: from the top of its tallest letter to the bottom of its lowest.
        let rect: CGRect
        /// All its letters, around `origin`.
        let path: CGPath
        /// Each letter on its own (for typing), nil when a letter has no outline (emoji).
        let glyphs: [Glyph]?
        let characterCount: Int
        /// The characters of its word before it.
        let characterOffset: Int
    }

    let id = UUID()
    let dialogue: Bool
    let fontSize: CGFloat
    let pieces: [Piece]
    /// Pieces are appended in logical word order, even for right-to-left
    /// writing. Retain the spans to avoid rescanning every other word.
    let pieceRanges: [Range<Int>]
    /// Each word's box (all its pieces).
    let wordRects: [CGRect]
    /// Ink is not always inside the typographic box used for animation.
    let dialogueInk: [CGRect]
    /// Each line's box.
    let lines: [CGRect]
    /// Around all the text.
    let textBounds: CGRect
    /// The text's place in the frame, the middle the whole title scales around.
    let block: CGRect

    static func font(_ name: String, size: CGFloat) -> UIFont {
        if let font = UIFont(name: name, size: size) { return font }
        // Impact and other heavy faces iPhones lack: the nearest heavy one there is.
        let lower = name.lowercased()
        if lower.contains("impact") || lower.contains("heavy") || lower.contains("black") {
            return UIFont(name: "Futura-CondensedExtraBold", size: size) ?? .systemFont(ofSize: size, weight: .heavy)
        }
        return .boldSystemFont(ofSize: size)
    }

    static func attributed(_ text: String, font: CTFont) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ])
    }

    init(_ content: TitleContent, size: CGSize) {
        dialogue = GameDialogue.matches(content)
        let text = dialogue ? Self.dialogueText(content.displayText) : content.displayText
        let margin = size.width * 0.06
        let width = max(1, size.width - margin * 2)
        let requested = max(4, size.height * CGFloat(content.size))
        let font = dialogue ? Self.dialogueFont(text, letterHeight: requested, available: width)
            : TitleLayout.font(content.fontName, size: requested)
        fontSize = dialogue ? font.capHeight : requested
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = switch content.alignment {
        case .leading: .left
        case .center: .center
        case .trailing: .right
        }
        if dialogue { paragraph.lineBreakMode = .byClipping }

        // TextKit breaks the lines and says where each word lands.
        let storage = NSTextStorage(string: text, attributes: [.font: font, .paragraphStyle: paragraph])
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container)
        let top = (size.height - used.height) / 2
        block = CGRect(x: margin, y: top, width: width, height: used.height)

        var pieces: [Piece] = []
        let ranges = TitleContent.wordRanges(in: text)
        var spans: [Range<Int>] = []
        spans.reserveCapacity(ranges.count)
        for (w, range) in ranges.enumerated() {
            let first = pieces.count
            let characters = NSRange(range, in: text)
            let glyphRange = manager.glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
            manager.enumerateLineFragments(forGlyphRange: glyphRange) { fragment, _, _, lineGlyphs, _ in
                let glyphs = NSIntersectionRange(glyphRange, lineGlyphs)
                guard glyphs.length > 0 else { return }
                let chars = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
                guard let swiftRange = Range(chars, in: text) else { return }
                let pieceText = String(text[swiftRange])
                let location = manager.location(forGlyphAt: glyphs.location)
                // TextKit's first logical glyph can be at the right edge.
                // CTLine positions its run relative to the visual left edge.
                let last = manager.location(forGlyphAt: NSMaxRange(glyphs) - 1)
                let left = last.x < location.x ? manager.boundingRect(forGlyphRange: glyphs, in: container).minX
                    : fragment.minX + location.x
                let origin = CGPoint(x: margin + left, y: top + fragment.minY + location.y)
                let offset = text[range.lowerBound..<swiftRange.lowerBound].count
                pieces.append(TitleLayout.piece(pieceText, word: w, font: font as CTFont, origin: origin,
                                                characterOffset: offset))
            }
            spans.append(first..<pieces.count)
        }
        self.pieces = pieces
        pieceRanges = spans
        wordRects = spans.map { range in
            pieces[range].reduce(CGRect.null) { $0.union($1.rect) }
        }
        dialogueInk = dialogue ? spans.map { range in
            pieces[range].reduce(CGRect.null) { bounds, piece in
                guard !piece.path.isEmpty else { return bounds.union(piece.rect) }
                let ink = piece.path.boundingBoxOfPath.offsetBy(dx: piece.origin.x, dy: piece.origin.y)
                return bounds.union(piece.glyphs == nil ? ink.union(piece.rect) : ink)
            }
        } : []
        // Lines: pieces sharing a baseline.
        var lines: [CGFloat: CGRect] = [:]
        for p in pieces { lines[p.origin.y.rounded(), default: .null] = lines[p.origin.y.rounded(), default: .null].union(p.rect) }
        self.lines = lines.keys.sorted().compactMap { lines[$0] }
        textBounds = pieces.reduce(CGRect.null) { $0.union($1.rect) }
    }

    private static func piece(_ text: String, word: Int, font: CTFont, origin: CGPoint, characterOffset: Int) -> Piece {
        let line = CTLineCreateWithAttributedString(attributed(text, font: font))
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let whole = CGMutablePath()
        var glyphs: [Glyph]? = []
        for run in CTLineGetGlyphRuns(line) as? [CTRun] ?? [] {
            let count = CTRunGetGlyphCount(run)
            guard count > 0 else { continue }
            let attributes = CTRunGetAttributes(run) as NSDictionary
            // Core Text may use another font for letters this one lacks.
            let runFont = attributes[kCTFontAttributeName as String].map { $0 as! CTFont } ?? font
            var ids = [CGGlyph](repeating: 0, count: count)
            var positions = [CGPoint](repeating: .zero, count: count)
            var indices = [CFIndex](repeating: 0, count: count)
            CTRunGetGlyphs(run, CFRange(location: 0, length: count), &ids)
            CTRunGetPositions(run, CFRange(location: 0, length: count), &positions)
            CTRunGetStringIndices(run, CFRange(location: 0, length: count), &indices)
            for i in 0..<count {
                // Letters are drawn with y down, so the outline (y up) is flipped.
                var t = CGAffineTransform(translationX: positions[i].x, y: -positions[i].y).scaledBy(x: 1, y: -1)
                if let path = CTFontCreatePathForGlyph(runFont, ids[i], &t), !path.isEmpty {
                    whole.addPath(path)
                    glyphs?.append(Glyph(path: path, offset: indices[i]))
                } else if !TitleLayout.isBlank(text, utf16: indices[i]) {
                    glyphs = nil
                }
            }
        }
        return Piece(word: word, text: text, font: font, origin: origin,
                     rect: CGRect(x: origin.x, y: origin.y - ascent, width: width, height: ascent + descent),
                     path: whole, glyphs: glyphs, characterCount: text.count, characterOffset: characterOffset)
    }

    private static func isBlank(_ text: String, utf16 offset: Int) -> Bool {
        let units = text.utf16
        guard let i = units.index(units.startIndex, offsetBy: offset, limitedBy: units.endIndex),
              let c = String.Index(i, within: text), c < text.endIndex else { return true }
        return text[c].isWhitespace
    }
}
