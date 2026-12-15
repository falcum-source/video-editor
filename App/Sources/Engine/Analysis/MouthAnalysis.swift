import EditorCore
import Foundation
import Vision

extension VisionAnalysis {
    /// Avoid guessing who is speaking when two people share the frame.
    static func mouth(_ reader: FrameReader, range: TimeRange, progress: (Double) -> Void) throws -> TrackedPath? {
        var samples: [TrackSample] = []
        var ambiguous = false
        try reader.forEachFrame(in: range) { frame in
            progress(fraction(frame.time, in: range))
            let request = VNDetectFaceLandmarksRequest()
            try VNImageRequestHandler(cvPixelBuffer: frame.buffer, options: [:]).perform([request])
            let faces = request.results ?? []
            if faces.count > 1 {
                ambiguous = true
                return false
            }
            guard let face = faces.first, let points = face.landmarks?.outerLips?.normalizedPoints,
                  let left = points.map(\.x).min(), let right = points.map(\.x).max(),
                  let low = points.map(\.y).min(), let high = points.map(\.y).max(),
                  right > left, high > low else { return true }
            let rect = face.boundingBox
            let box = PictureBox(lowerLeftX: Double(rect.minX + left * rect.width),
                                 y: Double(rect.minY + low * rect.height),
                                 width: Double((right - left) * rect.width),
                                 height: Double((high - low) * rect.height))
            samples.append(TrackSample(time: frame.time, box: box))
            return true
        }
        guard !ambiguous, !samples.isEmpty else { return nil }
        return TrackedPath(samples)
    }
}
