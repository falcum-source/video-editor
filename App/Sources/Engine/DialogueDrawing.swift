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
    private let shade = UIColor.black.withAlphaComponent(0.5).cgColor
    let stroke: CGColor
    let depth: CGColor
    let offset: CGSize
    let glow: CGColor?
    let height: CGFloat

    init?(_ title: TitleContent, layout: TitleLayout) {
        guard layout.dialogue, let outline = title.outline, let shadow = title.shadow else { return nil }
        height = layout.fontSize
        offset = CGSize(width: title.shadowOffsetX * height, height: title.shadowOffsetY * height)
        stroke = UIColor(outline).cgColor
        depth = UIColor(shadow).cgColor
        glow = GameDialogue.glows(title) ? UIColor(outline).withAlphaComponent(0.75).cgColor : nil
    }

    func paint(in cg: CGContext, rect: CGRect, ink: CGRect, scale: CGFloat, pieces: ArraySlice<TitleLayout.Piece>,
               lineWidth: CGFloat, face: () -> Void) {
        func paintSample() {
            for piece in pieces where !piece.path.isEmpty {
                cg.saveGState()
                cg.translateBy(x: piece.origin.x, y: piece.origin.y)
                cg.setLineWidth(lineWidth)
                cg.saveGState()
                cg.translateBy(x: offset.width, y: offset.height)
                cg.setShadow(offset: CGSize(width: 0, height: height * 0.04), blur: height * 0.10,
                             color: shade)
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
            face()
        }

        // The caller has applied the instantaneous word transform. Integrate
        // a short, centred shutter in that coordinate system. Only the word
        // that is popping needs three samples. Others stay crisp.
        let spread = DialogueBounds.spread(scale)
        guard spread > 0.0001 else { return paintSample() }
        let region = DialogueBounds.layer(ink: ink, word: rect, height: height, scale: scale)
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
