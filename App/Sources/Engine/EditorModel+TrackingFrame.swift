import CoreImage
import EditorCore
import UIKit

extension EditorModel {
    // Use the upright, stabilised frame that the tracking box refers to. Timeline thumbnails
    // are rounded to half seconds, enough to miss a moving subject completely.
    @MainActor
    func trackingFrame(of clip: Clip, at time: Time, longSide: CGFloat = 640) async -> UIImage? {
        guard let item = project.mediaItem(clip.mediaID), item.kind == .video else { return nil }
        let context = Self.analysisContext
        guard let reader = try? FrameReader.make(for: item, library: library,
                                                 longSide: min(2048, max(640, longSide)), context: context) else {
            return nil
        }
        guard let window = TrackingWindow(clip: clip, at: time) else { return nil }
        let job = Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let frame = try? reader.trackingAnchor(window), !Task.isCancelled else { return nil }
            let input = CIImage(cvPixelBuffer: frame.buffer)
            let picture = AnalysisRenderer.stabilize(input, clip.stabilization, sourceTime: window.source)
            return context.createCGImage(picture, from: picture.extent)
        }
        let result = await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
        guard !Task.isCancelled, library.entry(item.id)?.asset === reader.asset else { return nil }
        return result.map { UIImage(cgImage: $0) }
    }
}
