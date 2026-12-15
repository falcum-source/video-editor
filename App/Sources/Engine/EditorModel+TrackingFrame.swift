import CoreImage
import EditorCore
import UIKit

extension EditorModel {
    // Use the upright, stabilised frame that the tracking box refers to. Timeline thumbnails
    // are rounded to half seconds, enough to miss a moving subject completely.
    @MainActor
    func trackingFrame(of clip: Clip, at time: Time) async -> UIImage? {
        guard let item = project.mediaItem(clip.mediaID), item.kind == .video else { return nil }
        let context = Self.analysisContext
        guard let reader = try? FrameReader.make(for: item, library: library, longSide: 640, context: context) else {
            return nil
        }
        let source = clip.sourceTime(at: time)
        let range = clip.sourceRange
        let job = Task.detached(priority: .userInitiated) { () -> CGImage? in
            var image: CGImage?
            func first(_ frame: FrameReader.Frame) -> Bool {
                let input = CIImage(cvPixelBuffer: frame.buffer)
                let picture = AnalysisRenderer.stabilize(input, clip.stabilization, sourceTime: source)
                image = context.createCGImage(picture, from: picture.extent)
                return false
            }
            if source < range.end {
                try? reader.forEachFrame(in: TimeRange(start: max(source, range.start), end: range.end), first)
            }
            if image == nil, !Task.isCancelled {
                try? reader.forEachFrameBackwards(in: range, first)
            }
            return image
        }
        let result = await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
        return result.map { UIImage(cgImage: $0) }
    }
}
