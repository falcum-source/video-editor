import EditorCore
import Foundation

/// Each background removal sees the output of the enabled effects before it.
/// Hash their full animation curves once per composition, never while drawing.
struct SubjectMaskInputs: Sendable {
    private struct Prefix: Sendable {
        let digest: Int
        let usesPixelScale: Bool
        let usesMotion: Bool
    }

    let source: Int
    private var prefixes: [Int: Prefix] = [:]

    init(source: Int, effects: [Effect], redacted: Bool = false) {
        self.source = source
        guard source != 0, let last = effects.lastIndex(where: { $0.enabled && $0.kind == .removeBackground })
        else { return }
        var digest = Hasher()
        var scaled = redacted
        var motion = false
        for (index, effect) in effects.enumerated() where effect.enabled {
            if effect.kind == .removeBackground {
                prefixes[index] = Prefix(digest: digest.finalize(), usesPixelScale: scaled, usesMotion: motion)
                if index == last { break }
            }
            digest.combine(effect)
            scaled = true
            if effect.kind == .motionBlur { motion = true }
        }
    }

    /// The decoder can supply a newer still revision. Fit changes upstream
    /// radii, and flow scales with speed and frame rate or can be unavailable.
    func key(at index: Int, picture: Int, pixelScale: CGFloat, motionScale: CGFloat?) -> Int {
        guard picture != 0, let prefix = prefixes[index] else { return 0 }
        guard prefix.usesPixelScale else { return picture }
        var digest = Hasher()
        digest.combine(picture)
        digest.combine(prefix.digest)
        digest.combine(pixelScale)
        if prefix.usesMotion { digest.combine(motionScale) }
        return digest.finalize()
    }
}
