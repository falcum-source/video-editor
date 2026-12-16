import CoreText
import EditorCore
import UIKit

extension TitleLayout {
    static func dialogueText(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Match cap height, not em height. A nominal 55 pt font would make
    /// capital letters only about 40 pt high on a 1000 pt canvas.
    private static func blackFont(height: CGFloat) -> UIFont {
        let face = UIFont.systemFont(ofSize: 100, weight: .black)
        return face.withSize(max(0.01, 100 * height / face.capHeight))
    }

    /// Include the opening 5% scale and the stroke plus offset on either
    /// side. Use the same type face and measurement for phrase grouping.
    static func dialogueWidth(_ text: String, letterHeight: CGFloat) -> CGFloat {
        lineWidth(dialogueText(text), font: blackFont(height: letterHeight))
    }

    private static func lineWidth(_ text: String, font: UIFont) -> CGFloat {
        let line = CTLineCreateWithAttributedString(attributed(text, font: font as CTFont))
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let ink = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let extra = ink.isNull ? 0 : max(0, -ink.minX, ink.maxX - width)
        return (width + 2 * extra + 0.24 * font.capHeight) * DialogueBounds.maximumScale
    }

    static func dialogueFont(_ text: String, letterHeight: CGFloat, available: CGFloat) -> UIFont {
        var font = blackFont(height: letterHeight)
        // Recheck after shrinking for fallback fonts and optical sizing.
        for _ in 0..<3 {
            let measured = lineWidth(text, font: font)
            guard measured > available else { break }
            font = font.withSize(max(0.01, font.pointSize * available / measured * 0.995))
        }
        return font
    }
}

/// Draw only into the word bitmap. Settled phrases, including glow and
/// extrusion, use the existing budgeted title cache in preview and export.
struct DialogueDrawing {
    let stroke: CGColor
    let depth: CGColor
    let glow: CGColor?
    let height: CGFloat
    let padding: CGFloat
    private let shade: CGColor
    private let shadeRadius: CGFloat
    private let offset: CGSize
    private let shadeOffset: CGSize

    /// Only bake the exact low-cost vector treatment. An edited shadow,
    /// translucent ink, emoji or a partial reveal needs the actual glyph
    /// alpha from the regular title path, including any fading characters.
    init?(_ title: TitleContent, layout: TitleLayout, state: TitleFrameState) {
        let old = title.animation.inStyle == .wordPop
        let preset = GameDialogue.preset.style.title
        let shared = title.shadow == preset.shadow && title.shadowRadius == preset.shadowRadius &&
            title.shadowOffsetX == preset.shadowOffsetX && title.shadowOffsetY == preset.shadowOffsetY
        guard layout.dialogue, let outline = title.outline, outline.alpha == 1,
              let extrusion = old ? title.shadow : title.extrude, extrusion.alpha == 1,
              title.color.alpha == 1, title.highlight == nil, title.emphasisColor == nil,
              state.words.allSatisfy({ $0.visibleCharacters == nil }),
              layout.pieces.allSatisfy({ $0.glyphs != nil }),
              old || shared || (title.shadow == RGBA(0, 0, 0, 0.5) && title.shadowRadius == 0.10
                      && title.shadowOffsetX == 0 && title.shadowOffsetY == 0.09),
              title.glow == nil || title.glowRadius == 0.18 else { return nil }
        let f = layout.fontSize
        height = f
        shade = old ? UIColor.black.withAlphaComponent(0.5).cgColor : UIColor(title.shadow ?? .clear).cgColor
        let radius: CGFloat = old ? 0.10 : CGFloat(title.shadowRadius)
        shadeRadius = radius * f
        let distance = old ? 0.09 : max(abs(title.shadowOffsetX), abs(title.shadowOffsetY))
        padding = max(0.65, CGFloat(title.outlineWidth + distance) + 3 * radius)
        offset = CGSize(width: (old ? title.shadowOffsetX : title.extrudeOffsetX) * f,
                        height: (old ? title.shadowOffsetY : title.extrudeOffsetY) * f)
        shadeOffset = old ? CGSize(width: 0, height: 0.04 * f)
            : CGSize(width: title.shadowOffsetX * f - offset.width, height: title.shadowOffsetY * f - offset.height)
        stroke = UIColor(outline).cgColor
        depth = UIColor(extrusion).cgColor
        if let color = title.glow {
            glow = color.alpha > 0 ? UIColor(color).cgColor : nil
        } else {
            glow = GameDialogue.glows(title) ? UIColor(outline).withAlphaComponent(0.75).cgColor : nil
        }
    }

    func paint(in cg: CGContext, pieces: ArraySlice<TitleLayout.Piece>, lineWidth: CGFloat) {
        for piece in pieces where !piece.path.isEmpty {
            cg.saveGState()
            cg.translateBy(x: piece.origin.x, y: piece.origin.y)
            cg.setLineWidth(lineWidth)
            cg.saveGState()
            cg.translateBy(x: offset.width, y: offset.height)
            // The shadow is relative to the face, not the extrusion.
            cg.setShadow(offset: shadeOffset, blur: shadeRadius, color: shade)
            cg.setStrokeColor(depth)
            cg.setFillColor(depth)
            cg.addPath(piece.path)
            cg.drawPath(using: .fillStroke)
            cg.restoreGState()
            if let glow {
                cg.setShadow(offset: .zero, blur: height * 0.18, color: glow)
                cg.setStrokeColor(stroke)
                cg.setFillColor(stroke)
                cg.addPath(piece.path)
                cg.drawPath(using: .fillStroke)
            }
            cg.restoreGState()
        }
    }

    static func expose(in cg: CGContext, rect: CGRect, ink: CGRect, height: CGFloat,
                       scale: CGFloat, blur: Double?, padding: CGFloat, paintSample: () -> Void) {
        // The caller has applied the instantaneous word transform. Integrate
        // a short, centred shutter in that coordinate system. Only the word
        // that is popping needs three samples. Others stay crisp.
        let spread = blur.map { DialogueBounds.shutter(blur: $0, extent: rect, height: height) } ?? DialogueBounds.spread(scale)
        guard spread > 0.0001 else { return paintSample() }
        let region = DialogueBounds.layer(ink: ink, word: rect, height: height, scale: scale, blur: blur,
                                          padding: padding)
        cg.saveGState()
        cg.beginTransparencyLayer(in: region, auxiliaryInfo: nil)
        cg.setBlendMode(.plusLighter)
        cg.setAlpha(1 / 3)
        for sample in [1 - spread, 1, 1 + spread] {
            cg.saveGState()
            cg.beginTransparencyLayer(in: region, auxiliaryInfo: nil)
            cg.translateBy(x: rect.midX, y: rect.midY)
            cg.scaleBy(x: sample, y: sample)
            cg.translateBy(x: -rect.midX, y: -rect.midY)
            paintSample()
            cg.endTransparencyLayer()
            cg.restoreGState()
        }
        cg.endTransparencyLayer()
        cg.restoreGState()
    }
}
