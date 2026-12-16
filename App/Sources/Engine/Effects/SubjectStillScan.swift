import AVFoundation
import CoreImage
import EditorCore
import Vision

enum SubjectStillError: LocalizedError {
    case changed, unreadable, empty, failed

    var errorDescription: String? {
        switch self {
        case .changed: return "The clip, playhead or file changed. Close and start again."
        case .unreadable: return "Couldn’t open the original frame. Use a local SDR photo or video."
        case .empty: return "No separate subject found. Try another frame with a clearer outline."
        case .failed: return "Couldn’t extract this subject. Try another frame."
        }
    }
}

/// One request and one observation per sheet. Only immutable images and
/// the small label map leave this actor. No subject ID survives a review.
actor SubjectStillScan {
    /// Only Vision's cancellation method can run concurrently with perform.
    private final class Detection: @unchecked Sendable {
        private let request = VNGenerateForegroundInstanceMaskRequest()

        func perform(_ handler: VNImageRequestHandler) throws -> VNInstanceMaskObservation? {
            try Task.checkCancellation()
            try handler.perform([request])
            return request.results?.first
        }

        func cancel() { request.cancel() }
    }

    private var input: (CGImage, VNImageRequestHandler, VNInstanceMaskObservation)?

    func scan(_ source: SubjectStillSource) async throws -> (CGImage, SubjectStillMap) {
        input = nil
        try Task.checkCancellation()
        guard MediaFileIdentity.readOnWorker(source.url) == source.revision else { throw SubjectStillError.changed }
        let image: CGImage
        if source.item.kind == .image {
            guard let still = StillImage.decode(source.url, side: SubjectStillPolicy.side) else {
                throw SubjectStillError.unreadable
            }
            image = still
        } else {
            let asset = AVURLAsset(url: source.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: source.item.width, height: source.item.height)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            let sample = ColorFrames.sampleTime(source.clip.sourceTime(at: source.time), duration: source.item.duration,
                                                reversed: source.clip.reversed && !source.clip.freeze)
            image = try await generator.image(at: sample.cm).image
        }
        try Task.checkCancellation()
        guard image.width == source.item.width, image.height == source.item.height,
              SubjectStillPolicy.fits(width: image.width, height: image.height),
              MediaFileIdentity.readOnWorker(source.url) == source.revision else { throw SubjectStillError.changed }
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        let detection = Detection()
        let observation = try await withTaskCancellationHandler {
            try detection.perform(handler)
        } onCancel: {
            detection.cancel()
        }
        try Task.checkCancellation()
        guard let observation,
              let map = Self.labels(observation.instanceMask, instances: observation.allInstances) else {
            throw SubjectStillError.empty
        }
        input = (image, handler, observation)
        return (image, map)
    }

    private static func labels(_ buffer: CVPixelBuffer, instances: IndexSet) -> SubjectStillMap? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent8,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        return SubjectStillMap(UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self),
                                                  count: CVPixelBufferGetDataSize(buffer)),
                               width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                               stride: CVPixelBufferGetBytesPerRow(buffer), instances: instances)
    }

    func extract(_ id: Int) throws -> CGImage {
        try Task.checkCancellation()
        guard let (image, handler, observation) = input, observation.allInstances.contains(id) else {
            throw SubjectStillError.empty
        }
        let buffer = try observation.generateScaledMaskForImage(forInstances: IndexSet(integer: id), from: handler)
        try Task.checkCancellation()
        let mask = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
        return try Self.cut(image, mask: mask)
    }

    /// Use the matte only for coverage. Keep the original RGB profile and
    /// multiply existing alpha, including partially transparent PNG edges.
    static func cut(_ image: CGImage, mask: CIImage) throws -> CGImage {
        let source = CIImage(cgImage: image)
        guard mask.extent == source.extent else { throw SubjectStillError.failed }
        let clear = CIImage(color: .clear).cropped(to: source.extent)
        let output = source.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: clear, kCIInputMaskImageKey: mask
        ])
        let rgb = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
        guard let space = rgb ?? CGColorSpace(name: CGColorSpace.sRGB),
              let result = ColorFrames.context.createCGImage(output, from: source.extent, format: .RGBA8,
                                                             colorSpace: space, deferred: false) else {
            throw SubjectStillError.failed
        }
        return result
    }
}
