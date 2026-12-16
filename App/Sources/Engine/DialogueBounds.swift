import EditorCore
import Foundation

/// The inner shutter samples scale about the same typographic centre as
/// the word pop. The actual ink can be asymmetric, especially with accents.
enum DialogueBounds {
    static let maximumScale: CGFloat = 1.05 * 1.014

    static func spread(_ scale: CGFloat) -> CGFloat {
        min(0.014, max(0, (scale - 1) * 0.28))
    }

    private static func scaled(_ rect: CGRect, about word: CGRect, by s: CGFloat) -> CGRect {
        CGRect(x: word.midX + (rect.minX - word.midX) * s,
               y: word.midY + (rect.minY - word.midY) * s,
               width: rect.width * s, height: rect.height * s)
    }

    /// Before the outer pop transform. Reserve the stroke, three glow
    /// radii and antialiasing on all sides, including on the outer sample.
    static func layer(ink: CGRect, word: CGRect, height: CGFloat, scale: CGFloat) -> CGRect {
        let delta = spread(scale)
        let pad = height * 0.65 + 2
        let bounds = delta == 0 ? ink : scaled(ink, about: word, by: 1 + delta)
            .union(scaled(ink, about: word, by: 1 - delta))
        return bounds.insetBy(dx: -pad, dy: -pad)
    }

    /// No backing pixels for words that have not been spoken yet.
    static func raster(ink: [CGRect], words: [CGRect], states: [TitleWordState], height: CGFloat) -> CGRect {
        var result = CGRect.null
        for (i, word) in words.enumerated() where !word.isNull && !ink[i].isNull {
            let state = i < states.count ? states[i] : TitleWordState()
            guard state.opacity > 0.001, state.scale > 0.001 else { continue }
            let scale = CGFloat(state.scale)
            let layer = layer(ink: ink[i], word: word, height: height, scale: scale)
            result = result.union(scaled(layer, about: word, by: scale))
        }
        return result.isNull ? .null : result.integral
    }
}
