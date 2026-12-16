import EditorCore
import Foundation
#if canImport(UIKit)
import CoreImage
#endif

/// Sample just the two 40 ms pops at 60 fps. Both holds reuse a settled
/// image and the final fade changes only its opacity.
struct DialoguePreview: Equatable, Sendable {
    let title: TitleContent
    let animated: Bool
    static let duration = Time(seconds: 2.4)
    static let size = CGSize(width: 248, height: 108)

    init(look: TitleContent, animated: Bool) {
        self.animated = animated
        var sample = TitleContent(text: "Let's go!").withLook(of: look)
        sample.words = [
            TitleWord(text: "Let's", start: .zero, duration: .init(seconds: 0.45)),
            TitleWord(text: "go!", start: .init(seconds: 0.45), duration: .init(seconds: 0.7))
        ]
        title = sample
    }

    var times: [Time] {
        guard animated else { return [Time(seconds: 1.9)] }
        return title.words.flatMap { word in
            (0...3).map { word.start + FrameRate.fps60.time(ofFrame: Int64($0)) }
        }
    }

    var fade: Time {
        title.animation.outStyle == .fade ? min(GameDialogue.fade, title.animation.outDuration) : .zero
    }
}

#if canImport(UIKit)
actor DialoguePreviewRenderer {
    static let shared = DialoguePreviewRenderer()

    func frames(for request: DialoguePreview) -> [CGImage] {
        // Keep sample glyphs out of the editor's cache. The short-lived renderer
        // still shares layout and word bitmaps between this sample's frames.
        let renderer = TitleRenderer()
        let size = DialoguePreview.size
        var title = request.title
        title.size = 33 / Double(size.height)
        var frames: [CGImage] = []
        for time in request.times {
            guard !Task.isCancelled else { return [] }
            let state = GameDialogue.frame(title, at: time, clipDuration: DialoguePreview.duration)
            guard let image = renderer.image(title, size: size, state: state),
                  let result = ColorFrames.context.createCGImage(image, from: CGRect(origin: .zero, size: size)) else {
                return []
            }
            frames.append(result)
        }
        return frames
    }
}
#endif
