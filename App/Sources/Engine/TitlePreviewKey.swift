import EditorCore
import Foundation

/// Only the title's own pixels. Transforms, fades, effects and transitions
/// are applied to that picture later by the compositor, on every frame.
final class TitlePreviewKey: NSObject {
    private let content: TitleContent
    private let size: CGSize

    init?(_ content: TitleContent, size: CGSize) {
        guard !content.isAnimated else { return nil }
        self.content = content
        self.size = size
    }

    // Keep hashing independent of the number of timed words. Check every
    // style field and emphasis flag for equality, even on the same clip.
    override var hash: Int { content.text.hashValue }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? TitlePreviewKey else { return false }
        return size == other.size && content == other.content
    }
}
