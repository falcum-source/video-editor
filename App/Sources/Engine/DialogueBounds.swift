import EditorCore
import Foundation

/// The inner shutter samples scale about the same typographic centre as
/// the word pop. The actual ink can be asymmetric, especially with accents.
enum DialogueBounds {
    static let maximumScale: CGFloat = 1.05 * 1.014

    static func spread(_ scale: CGFloat) -> CGFloat {
        min(0.014, max(0, (scale - 1) * 0.28))
    }

    /// Shared snap uses the amount from the animation clock, independent
    /// of any other scaling (notably emphasis). The full shutter spans 4%
    /// of a letter height at the outer edge, even on long lines.
    static func shutter(blur: Double, extent: CGRect, height: CGFloat) -> CGFloat {
        0.04 * CGFloat(min(1, max(0, blur))) * height / max(height, extent.width, extent.height, 1)
    }

    private static func scaled(_ rect: CGRect, about word: CGRect, by s: CGFloat) -> CGRect {
        CGRect(x: word.midX + (rect.minX - word.midX) * s,
               y: word.midY + (rect.minY - word.midY) * s,
               width: rect.width * s, height: rect.height * s)
    }

    /// Before the outer pop transform. Reserve the stroke, soft shadow or
    /// legacy glow and antialiasing, including on the outer shutter sample.
    static func layer(ink: CGRect, word: CGRect, height: CGFloat, scale: CGFloat,
                      blur: Double? = nil, padding: CGFloat = 0.65) -> CGRect {
        let delta = blur.map { shutter(blur: $0, extent: word, height: height) } ?? spread(scale)
        let pad = height * padding + 2
        let bounds = delta == 0 ? ink : scaled(ink, about: word, by: 1 + delta)
            .union(scaled(ink, about: word, by: 1 - delta))
        return bounds.insetBy(dx: -pad, dy: -pad)
    }

    /// No backing pixels for words that have not been spoken yet.
    static func raster(ink: [CGRect], words: [CGRect], states: [TitleWordState], height: CGFloat,
                       legacy: Bool = true, padding: CGFloat = 0.65) -> CGRect {
        var result = CGRect.null
        for (i, word) in words.enumerated() where !word.isNull && !ink[i].isNull {
            let state = i < states.count ? states[i] : TitleWordState()
            guard state.opacity > 0.001, state.scale > 0.001,
                  state.visibleCharacters != 0 || state.nextCharacterOpacity > 0.001 else { continue }
            let scale = CGFloat(state.scale)
            let layer = layer(ink: ink[i], word: word, height: height, scale: scale,
                              blur: legacy ? nil : state.blur, padding: padding)
            result = result.union(scaled(layer, about: word, by: scale))
        }
        return result.isNull ? .null : result.integral
    }
}
