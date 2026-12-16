import CoreImage
import EditorCore
import Foundation
import simd
import Vision

/// What Apple's Vision finds in a clip's frames, as the core's types: the picture's motion (for stabilisation), a
/// followed box, faces, and the subject (for reframing). Each runs on the calling thread and stops with the calling
/// task (`CancellationError`). Frames come upright and small from a `FrameReader`.
///
/// Vision's rectangles are 0…1 of the picture from its LOWER-left corner (`PictureBox(lowerLeftX:…)`), and its
/// registration transforms are in the picture's pixels, also from the lower-left corner (y up).
enum VisionAnalysis {
    /// How the registration's pixel space runs. Vision documents a lower-left origin for its normalised
    /// coordinates; if a device shows that registration transforms run with y down instead (stabilised clips then
    /// shake twice as much up and down, and turn the wrong way), flip this.
    static var registrationYUp = true

    // MARK: Stabilisation

    /// How the picture moves from each frame to the next over a stretch of media time.
    static func measureMotion(_ reader: FrameReader, mediaID: UUID, range: TimeRange,
                              progress: (Double) -> Void) throws -> MotionAnalysis {
        var times: [Time] = [], steps: [CameraPose] = []
        var previous: CVPixelBuffer?
        let width = Double(reader.size.width), height = Double(reader.size.height)
        // Points spread over the picture, to read the transform at (in its pixels, as Vision has them).
        let shares: [(x: Double, y: Double)] = [(0.1, 0.1), (0.9, 0.1), (0.9, 0.9), (0.1, 0.9), (0.5, 0.5),
                                                (0.5, 0.15), (0.5, 0.85), (0.15, 0.5), (0.85, 0.5)]
        let probes: [(x: Double, y: Double)] = shares.map { (x: $0.x * width, y: $0.y * height) }
        func centred(_ p: (x: Double, y: Double)) -> (x: Double, y: Double) {
            let y = registrationYUp ? height / 2 - p.y : p.y - height / 2
            return ((p.x - width / 2) / height, y / height)
        }
        try reader.forEachFrame(in: range) { frame in
            defer {
                previous = frame.buffer
                progress(fraction(frame.time, in: range))
            }
            times.append(frame.time)
            guard let before = previous else { steps.append(.identity); return true }
            steps.append(motion(from: before, to: frame.buffer, probes: probes, centred: centred) ?? .identity)
            return true
        }
        return MotionAnalysis(mediaID: mediaID, sourceRange: range, aspect: reader.aspect, times: times, steps: steps)
    }

    /// How the content moved from `previous` to `current`: Vision aligns the current frame (the floating picture)
    /// onto the previous one (the reference), so the content's motion is the other way round.
    private static func motion(from previous: CVPixelBuffer, to current: CVPixelBuffer, probes: [(x: Double, y: Double)],
                               centred: ((x: Double, y: Double)) -> (x: Double, y: Double)) -> CameraPose? {
        let handler = VNImageRequestHandler(cvPixelBuffer: previous, options: [:])
        let homography = VNHomographicImageRegistrationRequest(targetedCVPixelBuffer: current, options: [:])
        if (try? handler.perform([homography])) != nil,
           let warp = (homography.results?.first as? VNImageHomographicAlignmentObservation)?.warpTransform {
            var from: [(x: Double, y: Double)] = [], to: [(x: Double, y: Double)] = []
            for p in probes {
                let v = simd_mul(warp, SIMD3<Float>(Float(p.x), Float(p.y), 1))
                guard abs(v.z) > 1e-6 else { continue }
                // The current frame's point p shows what was at `v` in the previous frame.
                from.append(centred((x: Double(v.x / v.z), y: Double(v.y / v.z))))
                to.append(centred(p))
            }
            if let pose = CameraPose.fit(from: from, to: to), plausible(pose) { return pose }
        }
        let translation = VNTranslationalImageRegistrationRequest(targetedCVPixelBuffer: current, options: [:])
        guard (try? handler.perform([translation])) != nil,
              let t = (translation.results?.first as? VNImageTranslationAlignmentObservation)?.alignmentTransform else { return nil }
        let back = centred((x: Double(t.tx), y: Double(t.ty))), origin = centred((x: 0, y: 0))
        // Moving the current frame by t lines it up with the previous one: the content moved by −t.
        return CameraPose(x: -(back.x - origin.x), y: -(back.y - origin.y))
    }

    /// A frame-to-frame move that a camera can make (a failed match can give wild numbers).
    private static func plausible(_ p: CameraPose) -> Bool {
        p.isFiniteValue && abs(p.x) < 0.5 && abs(p.y) < 0.5 && abs(p.angle) < 0.35 && abs(p.logScale) < 0.3
    }

    // MARK: Tracking a box

    /// Optional tighter bounds and loss checks for following a chosen speaker.
    /// A rejected step ends only that sweep. Throwing discards both sweeps.
    struct TrackingPolicy {
        let range: TimeRange
        let reversePiece: Time
        let accept: (TrackSample?, TrackSample, CVPixelBuffer) throws -> Bool
    }

    /// Both directions start on the exact upright frame used by the inspector.
    static func track(_ reader: FrameReader, box: PictureBox, window: TrackingWindow, backwards: Bool,
                      policy: TrackingPolicy? = nil, progress: (Double) -> Void) throws -> TrackedPath {
        let anchor = try reader.trackingAnchor(window)
        let seed = TrackSample(time: window.source, box: box)
        if let policy, try !policy.accept(nil, seed, anchor.buffer) { return TrackedPath([]) }
        let directions = backwards ? [false, true] : [false]
        let ranges = directions.map { backwards -> TimeRange in
            let sweep = window.sweep(from: anchor.time, backwards: backwards)
            guard let policy else { return sweep }
            let start = max(sweep.start, policy.range.start)
            return TimeRange(start: start, end: max(start, min(sweep.end, policy.range.end)))
        }
        let total = max(1, ranges.reduce(0.0) { $0 + Double($1.duration.flicks) })
        var done = 0.0
        var samples: [TrackSample] = []
        for (reversed, range) in zip(directions, ranges) where !range.isEmpty {
            try Task.checkCancellation()
            let weight = Double(range.duration.flicks) / total
            let found = try follow(reader, box: box, anchor: anchor, window: window, range: range, reversed: reversed, policy: policy) {
                progress(done + $0 * weight)
            }
            samples.append(contentsOf: found)
            done += weight
        }
        samples.append(seed)
        return TrackedPath(samples)
    }

    private static func follow(_ reader: FrameReader, box: PictureBox, anchor: FrameReader.Frame,
                               window: TrackingWindow, range: TimeRange, reversed: Bool, policy: TrackingPolicy?,
                               progress: (Double) -> Void) throws -> [TrackSample] {
        let r = box.lowerLeft
        let rect = CGRect(x: r.x, y: r.y, width: r.width, height: r.height)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard rect.width > 0.002, rect.height > 0.002 else { return [] }
        let request = VNTrackObjectRequest(detectedObjectObservation: VNDetectedObjectObservation(boundingBox: rect))
        request.trackingLevel = .accurate
        let sequence = VNSequenceRequestHandler()
        var samples: [TrackSample] = []
        // A bounding box alone is not a reference image. Vision must see
        // the selected frame before it can search for it in another frame.
        try sequence.perform([request], on: anchor.buffer)
        if let seed = request.results?.first as? VNDetectedObjectObservation { request.inputObservation = seed }
        func each(_ frame: FrameReader.Frame) throws -> Bool {
            progress(reversed ? 1 - fraction(frame.time, in: range) : fraction(frame.time, in: range))
            guard let time = window.sampleTime(frame.time, duration: frame.duration,
                                               anchor: anchor.time, backwards: reversed) else { return true }
            guard (try? sequence.perform([request], on: frame.buffer)) != nil,
                  let seen = request.results?.first as? VNDetectedObjectObservation, seen.confidence >= 0.3 else { return false }
            request.inputObservation = seen
            let b = seen.boundingBox
            let sample = TrackSample(time: time,
                                     box: PictureBox(lowerLeftX: Double(b.minX), y: Double(b.minY),
                                                     width: Double(b.width), height: Double(b.height)),
                                     confidence: Double(seen.confidence))
            if let policy {
                let previous = samples.last ?? TrackSample(time: window.source, box: box)
                guard try policy.accept(previous, sample, frame.buffer) else { return false }
            }
            samples.append(sample)
            return true
        }
        if reversed {
            try reader.forEachFrameBackwards(in: range, piece: policy?.reversePiece ?? Time(seconds: 1)) { try each($0) }
        } else {
            try reader.forEachFrame(in: range) { try each($0) }
        }
        return samples
    }

    // MARK: Faces and subjects

    /// The faces in frames about `perSecond` times a second.
    static func detectFaces(_ reader: FrameReader, range: TimeRange, perSecond: Double,
                            progress: (Double) -> Void) throws -> [DetectedFrame] {
        var out: [DetectedFrame] = []
        try sampled(reader, range: range, perSecond: perSecond, progress: progress) { frame in
            out.append(DetectedFrame(time: frame.time, boxes: faces(in: frame.buffer)))
        }
        return out
    }

    /// Where the subject is in frames about `perSecond` times a second: the largest face, else the middle of what
    /// draws the eye (attention saliency, weighted by size and certainty). Frames with neither are left out.
    static func findSubject(_ reader: FrameReader, range: TimeRange, perSecond: Double,
                            progress: (Double) -> Void) throws -> TrackedPath {
        var samples: [TrackSample] = []
        try sampled(reader, range: range, perSecond: perSecond, progress: progress) { frame in
            if let face = faces(in: frame.buffer).max(by: { $0.width * $0.height < $1.width * $1.height }) {
                samples.append(TrackSample(time: frame.time, box: face))
                return
            }
            let handler = VNImageRequestHandler(cvPixelBuffer: frame.buffer, options: [:])
            let request = VNGenerateAttentionBasedSaliencyImageRequest()
            guard (try? handler.perform([request])) != nil,
                  let objects = (request.results?.first as? VNSaliencyImageObservation)?.salientObjects, !objects.isEmpty else { return }
            var x = 0.0, y = 0.0, total = 0.0
            for o in objects {
                let b = PictureBox(lowerLeftX: Double(o.boundingBox.minX), y: Double(o.boundingBox.minY),
                                   width: Double(o.boundingBox.width), height: Double(o.boundingBox.height))
                let weight = max(0.01, Double(o.confidence)) * max(1e-4, b.width * b.height)
                x += b.centerX * weight; y += b.centerY * weight; total += weight
            }
            guard total > 0 else { return }
            samples.append(TrackSample(time: frame.time, box: PictureBox(centerX: x / total, centerY: y / total, width: 0, height: 0)))
        }
        return TrackedPath(samples)
    }

    private static func faces(in buffer: CVPixelBuffer) -> [PictureBox] {
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, options: [:])
        let request = VNDetectFaceRectanglesRequest()
        guard (try? handler.perform([request])) != nil else { return [] }
        return (request.results ?? []).map {
            PictureBox(lowerLeftX: Double($0.boundingBox.minX), y: Double($0.boundingBox.minY),
                       width: Double($0.boundingBox.width), height: Double($0.boundingBox.height))
        }
    }

    /// Calls `each` for frames about `perSecond` apart (every frame when the file has fewer).
    private static func sampled(_ reader: FrameReader, range: TimeRange, perSecond: Double, progress: (Double) -> Void,
                                _ each: (FrameReader.Frame) throws -> Void) throws {
        // Apply the same 4 ms tolerance before converting and rotating a
        // decoded frame. A 30 fps file still gives every other frame at 15 Hz.
        let gap = Time(seconds: 1 / max(1, perSecond)) - Time(seconds: 0.004)
        try reader.forEachFrame(in: range, every: gap) { frame in
            progress(fraction(frame.time, in: range))
            try each(frame)
            return true
        }
    }

    static func fraction(_ time: Time, in range: TimeRange) -> Double {
        guard range.duration > .zero else { return 1 }
        return min(1, max(0, Double((time - range.start).flicks) / Double(range.duration.flicks)))
    }
}

private extension CameraPose {
    var isFiniteValue: Bool { x.isFinite && y.isFinite && angle.isFinite && logScale.isFinite }
}
