import EditorCore
import Foundation
import Vision

extension VisionAnalysis {
    /// Avoid guessing who is speaking when two people share the frame.
    static func mouth(_ reader: FrameReader, target: MouthBlur, progress: (Double) -> Void) throws -> TrackedPath? {
        var observations = MouthBlur.Observations(target)
        // A variable-rate sample can start before the nominal one-frame
        // preroll and still be visible at the beginning of this word.
        try reader.forEachFrame(in: target.readRange, includePreroll: true) { frame in
            let interval = TimeRange(start: frame.time, duration: frame.duration > .zero ? frame.duration : target.nominalFrame)
            guard interval.overlaps(target.source) else { return true }
            progress(fraction(frame.time, in: target.readRange))
            let request = VNDetectFaceLandmarksRequest()
            try VNImageRequestHandler(cvPixelBuffer: frame.buffer, options: [:]).perform([request])
            let mouths = (request.results ?? []).map { face -> PictureBox? in
                guard let points = face.landmarks?.outerLips?.normalizedPoints else { return nil }
                return MouthBlur.lips(face: face.boundingBox, points: points)
            }
            return observations.record(frame: interval, mouths: mouths)
        }
        return observations.path
    }
}
