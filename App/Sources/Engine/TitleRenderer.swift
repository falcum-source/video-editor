import CoreImage
import CoreText
import EditorCore
import UIKit

/// Draws titles and captions as pictures the size of the frame. The movement itself is worked out in the core
/// (`TitleContent.layout`); here it is drawn.
///
/// Three steps, each kept while it is used, so a title that isn't moving costs almost nothing per frame:
/// - the layout: where every word sits, as glyph outlines (per text, font, size and frame size);
/// - the pictures: the box behind the text, and the words in their colours with their outline (per look and per
///   word state, so only word-by-word animation draws again, and only while a word moves);
/// - the whole title's fade, scale and slide, and its shadow, are done by Core Image on the graphics chip.
final class TitleRenderer {
    static let shared = TitleRenderer()

    private final class Picture {
        let image: CIImage
        init(_ image: CIImage) { self.image = image }
    }

    // NSCache is safe from several threads (the preview's and the export's compositors).
    private let layouts = NSCache<NSString, TitleLayout>()
    private let pictures = NSCache<NSString, Picture>()

    init() {
        layouts.countLimit = 64
        pictures.totalCostLimit = 128 << 20
    }

    /// The title as drawn at one moment, the size of the frame.
    func image(_ content: TitleContent, size: CGSize, state: TitleFrameState) -> CIImage? {
        guard size.width >= 1, size.height >= 1 else { return nil }
        let frame = CGRect(origin: .zero, size: size)
        let clear = CIImage(color: .clear).cropped(to: frame)
        let layout = self.layout(content, size: size)
        guard !layout.pieces.isEmpty, state.opacity > 0.001, state.scale > 0.001 else { return clear }
        let fontSize = layout.fontSize

        var picture = clear
        if let back = background(content, layout: layout, size: size) { picture = back.composited(over: picture) }
        if let words = words(content, layout: layout, state: state, size: size) {
            if let shadow = content.shadow, shadow.alpha > 0 {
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
            picture = picture.transformed(by: m)
            if state.opacity < 1 {
                picture = picture.applyingFilter("CIColorMatrix", parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(state.opacity)),
                ])
            }
        }
        // Always exactly the frame: the compositor fits a picture's extent into the frame.
        return picture.composited(over: clear).cropped(to: frame)
    }

    // MARK: Layout

    private func layout(_ content: TitleContent, size: CGSize) -> TitleLayout {
        let key = "\(content.displayText.hashValue)|\(content.fontName)|\(content.size)|\(content.alignment.rawValue)|\(Int(size.width))x\(Int(size.height))" as NSString
        if let made = layouts.object(forKey: key) { return made }
        let made = TitleLayout(content, size: size)
        layouts.setObject(made, forKey: key)
        return made
    }

    // MARK: Pictures

    /// The box (or pills) behind the text, nil when there is none.
    private func background(_ content: TitleContent, layout: TitleLayout, size: CGSize) -> CIImage? {
        guard content.backgroundStyle != .none, content.background.alpha > 0 else { return nil }
        let key = "back|\(content.background.hashValue)|\(content.backgroundStyle.rawValue)|\(layout.id)" as NSString
        if let made = pictures.object(forKey: key) { return made.image }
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
        pictures.setObject(Picture(image), forKey: key, cost: Int(region.width * region.height) * 4)
        return image
    }

    /// The words in their colours and outline, each moved as its state says.
    private func words(_ content: TitleContent, layout: TitleLayout, state: TitleFrameState, size: CGSize) -> CIImage? {
        let look = TitleRenderer.wordLook(content)
        let key = "words|\(look.hashValue)|\(state.words.hashValue)|\(layout.id)" as NSString
        if let made = pictures.object(forKey: key) { return made.image }

        let f = layout.fontSize
        let outline = content.outline.flatMap { $0.alpha > 0 && content.outlineWidth > 0 ? $0 : nil }
        let lineWidth = outline == nil ? 0 : CGFloat(content.outlineWidth) * f * 2
        // Room around the words for their outline, the highlight box and their movement.
        let biggest = state.words.map(\.scale).max() ?? 1
        let turn = state.words.map { abs($0.rotation) }.max() ?? 0
        let shift = state.words.map { max(abs($0.offsetX), abs($0.offsetY)) }.max() ?? 0
        let widest = layout.wordRects.map(\.width).max() ?? 0
        let room = lineWidth + f * (0.4 + CGFloat(shift)) + max(0, CGFloat(biggest) - 1) * max(widest, f) / 2
            + widest * CGFloat(sin(min(turn, 90) * .pi / 180)) / 2
        let region = layout.textBounds.insetBy(dx: -room, dy: -room).integral
            .intersection(CGRect(origin: .zero, size: size).insetBy(dx: -f * 2, dy: -f * 2))
        guard !region.isNull, region.width >= 1, region.height >= 1 else { return nil }

        let image = TitleRenderer.raster(region, in: size) { cg in
            cg.setLineJoin(.round)
            cg.setLineCap(.round)
            for (w, rect) in layout.wordRects.enumerated() {
                let ws = w < state.words.count ? state.words[w] : TitleWordState()
                guard !rect.isNull, ws.opacity > 0.001, ws.scale > 0.001, ws.visibleCharacters != 0 else { continue }
                cg.saveGState()
                cg.setAlpha(CGFloat(min(ws.opacity, 1)))
                // Around the word's middle: offset, turn (clockwise, as y points down here) and scale.
                cg.translateBy(x: rect.midX + CGFloat(ws.offsetX) * f, y: rect.midY + CGFloat(ws.offsetY) * f)
                cg.rotate(by: CGFloat(ws.rotation) * .pi / 180)
                cg.scaleBy(x: CGFloat(ws.scale), y: CGFloat(ws.scale))
                cg.translateBy(x: -rect.midX, y: -rect.midY)
                // One see-through layer per word, so its outline and fill fade together.
                cg.beginTransparencyLayer(auxiliaryInfo: nil)
                if ws.isCurrent, let back = content.highlightBackground, back.alpha > 0 {
                    let r = rect.insetBy(dx: -f * 0.18, dy: -f * 0.08)
                    UIColor(back).setFill()
                    UIBezierPath(roundedRect: r, cornerRadius: f * 0.18).fill()
                }
                var color = content.color
                if ws.emphasis, let e = content.emphasisColor { color = e }
                if ws.highlighted, let h = content.highlight { color = h }
                for piece in layout.pieces where piece.word == w {
                    TitleRenderer.draw(piece, visible: ws.visibleCharacters, in: cg, fill: color, outline: outline,
                                       lineWidth: lineWidth)
                }
                cg.endTransparencyLayer()
                cg.restoreGState()
            }
        }
        if let image {
            pictures.setObject(Picture(image), forKey: key, cost: Int(region.width * region.height) * 4)
        }
        return image
    }

    /// What of a title's look the words' picture depends on.
    private static func wordLook(_ c: TitleContent) -> [AnyHashable] {
        [c.color, c.outline, c.outlineWidth, c.highlight, c.highlightBackground, c.emphasisColor]
    }

    /// One piece of a word: its outline first (half of it is then covered by the fill, so it doesn't eat into the
    /// letters), then the fill.
    private static func draw(_ piece: TitleLayout.Piece, visible: Int?, in cg: CGContext, fill: RGBA, outline: RGBA?,
                             lineWidth: CGFloat) {
        var shown = piece.characterCount
        if let visible { shown = min(max(visible - piece.characterOffset, 0), piece.characterCount) }
        guard shown > 0 else { return }
        let cut = shown == piece.characterCount ? Int.max : String(piece.text.prefix(shown)).utf16.count

        guard let glyphs = piece.glyphs else {
            // Letters with no outline (emoji): drawn by Core Text, without the outline.
            let text = cut == Int.max ? piece.text : String(piece.text.prefix(shown))
            let line = CTLineCreateWithAttributedString(TitleLayout.attributed(text, font: piece.font))
            cg.saveGState()
            cg.setFillColor(UIColor(fill).cgColor)
            cg.translateBy(x: piece.origin.x, y: piece.origin.y)
            cg.scaleBy(x: 1, y: -1)
            cg.textPosition = .zero
            CTLineDraw(line, cg)
            cg.restoreGState()
            return
        }
        let path: CGPath
        if cut == Int.max {
            path = piece.path
        } else {
            let partial = CGMutablePath()
            for g in glyphs where g.offset < cut { partial.addPath(g.path) }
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
        var out = words.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(color.alpha)),
            "inputBiasVector": CIVector(x: CGFloat(color.red), y: CGFloat(color.green), z: CGFloat(color.blue), w: 0),
        ])
        let extent = words.extent
        if radius > 0.5 {
            out = out.clampedToExtent()
                .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius / 2])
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
    let fontSize: CGFloat
    let pieces: [Piece]
    /// Each word's box (all its pieces).
    let wordRects: [CGRect]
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
        let text = content.displayText
        fontSize = max(4, size.height * CGFloat(content.size))
        let font = TitleLayout.font(content.fontName, size: fontSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = switch content.alignment {
        case .leading: .left
        case .center: .center
        case .trailing: .right
        }
        let margin = size.width * 0.06
        let width = max(1, size.width - margin * 2)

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
        for (w, range) in ranges.enumerated() {
            let characters = NSRange(range, in: text)
            let glyphRange = manager.glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
            manager.enumerateLineFragments(forGlyphRange: glyphRange) { fragment, _, _, lineGlyphs, _ in
                let glyphs = NSIntersectionRange(glyphRange, lineGlyphs)
                guard glyphs.length > 0 else { return }
                let chars = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
                guard let swiftRange = Range(chars, in: text) else { return }
                let pieceText = String(text[swiftRange])
                let location = manager.location(forGlyphAt: glyphs.location)
                let origin = CGPoint(x: margin + fragment.minX + location.x, y: top + fragment.minY + location.y)
                let offset = text[range.lowerBound..<swiftRange.lowerBound].count
                pieces.append(TitleLayout.piece(pieceText, word: w, font: font as CTFont, origin: origin,
                                                characterOffset: offset))
            }
        }
        self.pieces = pieces
        wordRects = ranges.indices.map { w in
            pieces.filter { $0.word == w }.reduce(CGRect.null) { $0.union($1.rect) }
        }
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
                if let path = CTFontCreatePathForGlyph(runFont, ids[i], &t) {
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
