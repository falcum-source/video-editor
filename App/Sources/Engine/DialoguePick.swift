import AVFoundation
import EditorCore
import UIKit

extension DialogueTracking {
    enum PickFailure: LocalizedError {
        case picture, region, timeout

        var errorDescription: String? {
            switch self {
            case .picture: return "Choose a visible video frame with the speaker in view."
            case .region: return "Draw a box inside the picture around the speaker’s head."
            case .timeout: return "Tracking took too long. Try a shorter shot or move closer to the dialogue."
            }
        }
    }

    struct Pick: Sendable {
        let clip: Clip
        let time: Time
        let source: Source
        private let item: MediaItem

        init(clip: Clip, at time: Time, project: Project, library: MediaLibrary) throws {
            guard clip.range.contains(time), clip.isEnabled, project.clip(clip.id) == clip,
                  let item = project.mediaItem(clip.mediaID), item.kind == .video,
                  let entry = library.entry(item.id), entry.video != nil, let revision = entry.fileIdentity,
                  let window = TrackingWindow(clip: clip, at: time),
                  window.picture >= .zero, window.picture < min(item.duration, entry.length)
            else { throw PickFailure.picture }
            guard entry.asset.url.standardizedFileURL == library.url(item).standardizedFileURL else {
                throw Failure.changed
            }
            self.clip = clip
            self.time = time
            self.item = item
            source = Source(id: item.id, loadID: entry.loadID, revision: revision)
        }

        @MainActor
        func preview(in model: EditorModel) async throws -> UIImage {
            try await DialogueTracking.validate([source], in: model.library)
            let image = await model.trackingFrame(of: clip, at: time)
            try await DialogueTracking.validate([source], in: model.library)
            guard model.project.clip(clip.id) == clip, model.project.mediaItem(item.id) == item else {
                throw Failure.changed
            }
            guard let image else { throw PickFailure.picture }
            return image
        }

        /// Only read-only AV references and geometry cross to the worker.
        /// The mutable reader, buffer pool and Vision sequence are created
        /// and consumed there. Never send the editor or media library.
        private struct Input: @unchecked Sendable {
            let asset: AVURLAsset
            let track: AVAssetTrack
            let size: CGSize
            let transform: CGAffineTransform
        }

        /// Return the same upright, stabilised coordinates as automatic
        /// detections. The placement pass smooths once, in timeline time.
        func observations(for probes: [Probe], box: PictureBox, library: MediaLibrary,
                          isolation: isolated (any Actor)? = #isolation,
                          progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> [PictureBox?] {
            try await DialogueTracking.validate([source], in: library)
            guard DialoguePickPath.inside(box), box.width >= 0.04 - 1e-8, box.height >= 0.04 - 1e-8,
                  let window = TrackingWindow(clip: clip, at: time) else { throw PickFailure.region }
            let times = DialoguePickPath.times(probes, clip: clip)
            guard let range = DialoguePickPath.range(times, anchor: window.source, in: window.range) else {
                return Array(repeating: nil, count: probes.count)
            }
            guard let loaded = library.entry(item.id), loaded.loadID == source.loadID,
                  loaded.fileIdentity == source.revision, let video = loaded.video else { throw Failure.changed }
            let input = Input(asset: loaded.asset, track: video, size: loaded.naturalSize, transform: loaded.preferredTransform)
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(30))
            progress(0)
            let job = Task.detached(priority: .userInitiated) { () throws -> [PictureBox?] in
                try Task.checkCancellation()
                if clip.freeze { return times.map { $0 == nil ? nil : box } }
                let reader = try FrameReader(asset: input.asset, track: input.track, naturalSize: input.size,
                                             preferredTransform: input.transform, longSide: 512,
                                             context: EditorModel.analysisContext, revision: source.revision)
                let solution = clip.stabilization.flatMap { StabilizationLibrary.shared.solution(for: $0) }
                var seed = box
                if let setting = clip.stabilization {
                    guard let solution else { throw PickFailure.picture }
                    seed = solution.unstabilized(box, at: window.source, zoom: setting.crop)
                }
                // Keep at most a fifth of a second of downscaled frames per
                // reverse read, including for 120/240 fps game captures.
                let policy = VisionAnalysis.TrackingPolicy(range: range, reversePiece: Time(seconds: 0.2)) {
                    previous, sample, buffer in
                    try Task.checkCancellation()
                    guard clock.now < deadline else { throw PickFailure.timeout }
                    return DialoguePickPath.accepts(sample, after: previous) && Self.hasDetail(sample.box, in: buffer)
                }
                var percent = 0
                let path = try VisionAnalysis.track(reader, box: seed, window: window, backwards: true, policy: policy) { value in
                    let next = min(99, Int(value * 100))
                    if next > percent {
                        percent = next
                        progress(Double(next) / 100)
                    }
                }
                var boxes = DialoguePickPath.boxes(path, at: times)
                if let setting = clip.stabilization, let solution {
                    for i in boxes.indices {
                        guard let raw = boxes[i], let t = times[i] else { continue }
                        boxes[i] = solution.stabilized(raw, at: t, zoom: setting.crop)
                    }
                }
                return boxes
            }
            let boxes = try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
            try await DialogueTracking.validate([source], in: library)
            try Task.checkCancellation()
            guard clock.now < deadline else { throw PickFailure.timeout }
            progress(1)
            return boxes
        }

        /// A featureless region can get a stationary Vision match, even
        /// through a fade to black. Test contrast, not average brightness.
        private static func hasDetail(_ box: PictureBox, in buffer: CVPixelBuffer) -> Bool {
            let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
            guard box.width * Double(width) >= 8, box.height * Double(height) >= 8,
                  CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
                  CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return false }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { return false }
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            var low = 255, high = 0
            for row in 0..<8 {
                let y = box.centerY + 0.5 + (Double(row) - 3.5) * box.height / 8
                let rowIndex = min(height - 1, max(0, Int(y * Double(height))))
                let pixels = base.advanced(by: rowIndex * stride).assumingMemoryBound(to: UInt8.self)
                for column in 0..<8 {
                    let x = box.centerX + 0.5 + (Double(column) - 3.5) * box.width / 8
                    let i = min(width - 1, max(0, Int(x * Double(width)))) * 4
                    let level = (Int(pixels[i]) + 6 * Int(pixels[i + 1]) + 3 * Int(pixels[i + 2])) / 10
                    low = min(low, level)
                    high = max(high, level)
                    if high - low >= 12 { return true }
                }
            }
            return false
        }
    }
}
