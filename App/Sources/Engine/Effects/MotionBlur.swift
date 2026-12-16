import AVFoundation
import CoreImage
import EditorCore
import ImageIO
import os
import Vision

/// Where motion blur says what went wrong (a kernel that didn't load, optical flow that failed): nothing on screen
/// does, the clip is only drawn without the blur.
let motionBlurLog = Logger(subsystem: "Destinova", category: "motion-blur")

/// How a picture's content moves over one frame: optical flow laid over the picture (x and y motion in its first
/// two channels, rows running down), and what turns those numbers into the picture's pixels.
struct MotionField {
    var image: CIImage
    var scale: CGFloat
}

/// Motion blur, made like a camera's shutter: the clip's own movement (its keyframed position, size and turn) by
/// drawing it several times across the shutter, and the movement inside the picture by optical flow
/// (EffectRenderer's flowBlur).
enum MotionBlur {
    /// Most copies drawn for one frame.
    static let maxSamples = 16

    /// Places the picture in the frame, blurred along the clip's movement while the shutter is open (`shutter`
    /// degrees of a frame, centred on `time`). Without movement it is placed once, as without the effect.
    /// `original`: see `FrameLayer.original`.
    static func place(_ picture: CIImage, in size: CGSize, clip: Clip, at time: Time, frame: Time, shutter: Double,
                      original: CGFloat = 0) -> CIImage {
        let still = clip.transform(at: time)
        let extent = picture.extent
        guard shutter > 0, clip.keyframes.animatesPlacement, extent.width > 0, extent.height > 0 else {
            return Compositor.place(picture, in: size, still, original: original)
        }
        let open = frame.scaled(by: shutter / 360)
        let first = time - open.scaled(by: 0.5)
        func at(_ share: Double) -> ClipTransform { clip.transform(at: first + open.scaled(by: share)) }

        // How far the picture's corners travel while the shutter is open (through the middle, for turns).
        let a = Compositor.placement(extent, in: size, at(0), original: original)
        let m = Compositor.placement(extent, in: size, at(0.5), original: original)
        let b = Compositor.placement(extent, in: size, at(1), original: original)
        let corners = [CGPoint(x: extent.minX, y: extent.minY), CGPoint(x: extent.maxX, y: extent.minY),
                       CGPoint(x: extent.minX, y: extent.maxY), CGPoint(x: extent.maxX, y: extent.maxY)]
        var travel: CGFloat = 0
        for p in corners {
            let pa = p.applying(a), pm = p.applying(m), pb = p.applying(b)
            travel = max(travel, hypot(pm.x - pa.x, pm.y - pa.y) + hypot(pb.x - pm.x, pb.y - pm.y))
        }
        // About one copy every two pixels of travel.
        let count = min(maxSamples, Int((travel / 2).rounded(.up)))
        guard count > 1 else { return Compositor.place(picture, in: size, still, original: original) }

        // The copies added up, then divided by their number. Pictures are premultiplied, so where only some copies
        // cover a pixel it becomes partly see-through, as a moving edge should.
        var sum: CIImage?
        for i in 0..<count {
            let copy = Compositor.place(picture, in: size, at((Double(i) + 0.5) / Double(count)), original: original)
            sum = sum.map { copy.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: $0]) } ?? copy
        }
        guard let sum else { return Compositor.place(picture, in: size, still, original: original) }
        let k = 1 / CGFloat(count)
        return sum.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: k),
        ])
    }
}

extension ClipKeyframes {
    /// Whether the clip's place in the frame changes over time.
    var animatesPlacement: Bool { !scale.isEmpty || !x.isEmpty || !y.isEmpty || !rotation.isEmpty }
}

/// The optical flow of a video layer between its frame and the media frame before it, which the clip's own
/// "previous frame" track brings with every request (`FrameLayer.previous`). Nothing depends on which frame was drawn
/// before, so the blur is the same paused, scrubbing, playing and exporting.
///
/// Small copies of frames are kept for a moment: playing, the frame drawn now is the next frame's previous one.
/// The flows measured lately are kept too, so a paused frame drawn again (a slider being dragged) isn't measured
/// again. Only used on the compositor's queue: no locking.
final class MotionTracker {
    private struct Shot: Hashable {
        let clipID: UUID
        /// The media time shown, in flicks.
        let sourceTime: Int64
        /// The stabilisation it was steadied with (its hash), since that changes the picture.
        let variant: Int
        let width: Int
        let height: Int
    }

    private struct FlowKey: Hashable {
        let from: Shot
        let to: Shot
        let quality: Int
    }

    /// Small copies, oldest first.
    private var shots: [(Shot, CVPixelBuffer)] = []
    private var flows: [(FlowKey, CIImage)] = []
    private static let keptShots = 8
    private static let keptFlows = 4
    private var pools: [String: CVPixelBufferPool] = [:]
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    /// Failures logged so far (only some are, so a failing device doesn't log every frame).
    private var failures = 0

    /// How the clip's picture (the track's frame at timeline `time`, `fitting` its extent) moved since its media
    /// frame before, over one frame of what is drawn (`outputFrame`). nil at the clip's first media frame, for a
    /// clip that doesn't move through its media there, or if it can't be measured.
    /// Quality 2 measures it at a quarter of the picture's size, 3 at half.
    func field(clip: Clip, track: CMPersistentTrackID, previous lane: ShiftedLane,
               orientation: CGImagePropertyOrientation, request: AVAsynchronousVideoCompositionRequest, at time: Time,
               outputFrame: Time, quality: Int, fitting extent: CGRect, context: CIContext) -> MotionField? {
        let mediaFrame = lane.mediaFrame
        guard mediaFrame > .zero, extent.width >= 16, extent.height >= 16, !extent.isInfinite else { return nil }
        // How far through its media the clip moves in one drawn frame, in media frames (slow motion: less than one).
        let speed = abs(clip.speed(atClipTime: time - clip.start))
        let perFrame = speed * Double(outputFrame.flicks) / Double(mediaFrame.flicks)
        guard perFrame > 0.001, perFrame.isFinite else { return nil }
        let sourceTime = clip.sourceTime(at: time)
        // The frame before in the order the clip plays (a reversed clip plays the original backwards).
        let earlier = clip.reversed ? sourceTime + mediaFrame : sourceTime - mediaFrame
        // The clip's first media frame: nothing before it, so nothing to blur (that track holds the same frame).
        guard earlier >= .zero, earlier < lane.mediaLength else { return nil }
        guard let nowBuffer = request.sourceFrame(byTrackID: track),
              let beforeBuffer = request.sourceFrame(byTrackID: lane.track) else {
            fail("no frame from the clip's track or its previous-frame track at \(time.seconds) s")
            return nil
        }
        let now = AnalysisRenderer.stabilize(CIImage(cvPixelBuffer: nowBuffer).oriented(orientation), clip.stabilization,
                                             sourceTime: sourceTime)
        let before = AnalysisRenderer.stabilize(CIImage(cvPixelBuffer: beforeBuffer).oriented(orientation),
                                                clip.stabilization, sourceTime: earlier)

        let share: CGFloat = quality >= 3 ? 0.5 : 0.25
        let width = max(16, Int((extent.width * share / 2).rounded()) * 2)
        let height = max(16, Int((extent.height * share / 2).rounded()) * 2)
        let variant = clip.stabilization?.hashValue ?? 0
        let from = Shot(clipID: clip.id, sourceTime: earlier.flicks, variant: variant, width: width, height: height)
        let to = Shot(clipID: clip.id, sourceTime: sourceTime.flicks, variant: variant, width: width, height: height)
        let key = FlowKey(from: from, to: to, quality: quality)

        let raw: CIImage
        if let kept = flows.first(where: { $0.0 == key })?.1 {
            raw = kept
        } else {
            guard let smallBefore = small(before, as: from, context: context),
                  let smallNow = small(now, as: to, context: context) else {
                fail("couldn't make the small copies of the frames")
                return nil
            }
            guard let measured = measure(now: smallNow, before: smallBefore, quality: quality) else {
                fail("couldn't measure motion between the frames")
                return nil
            }
            raw = measured
            flows.append((key, measured))
            if flows.count > Self.keptFlows { flows.removeFirst() }
        }

        let flowWidth = raw.extent.width, flowHeight = raw.extent.height
        guard flowWidth > 0, flowHeight > 0 else { return nil }
        let image = raw
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: extent.width / flowWidth, y: extent.height / flowHeight)
                .concatenating(CGAffineTransform(translationX: extent.minX, y: extent.minY)))
        // The flow's numbers are pixels of the small copy Vision was given; into the picture's pixels, and from one
        // media frame to one drawn frame.
        return MotionField(image: image, scale: extent.width / CGFloat(width) * CGFloat(perFrame))
    }

    private func measure(now: CVPixelBuffer, before: CVPixelBuffer, quality: Int) -> CIImage? {
        // Vision's optical flow is unavailable on some simulator hosts. Use the same block
        // matcher there and if a device can't supply a field, including during export.
        #if !targetEnvironment(simulator)
        let request = VNGenerateOpticalFlowRequest(targetedCVPixelBuffer: before, options: [:])
        request.computationAccuracy = quality >= 3 ? .medium : .low
        request.outputPixelFormat = kCVPixelFormatType_TwoComponent16Half
        do {
            try VNImageRequestHandler(cvPixelBuffer: now, options: [:]).perform([request])
            if let flow = request.results?.first?.pixelBuffer {
                let raw = CIImage(cvPixelBuffer: flow, options: [.colorSpace: NSNull()])
                if !raw.extent.isEmpty { return raw }
            }
        } catch {
            fail("optical flow failed, using block matching: \(error.localizedDescription)")
        }
        #endif
        return BlockMotion.field(now: now, before: before)
    }

    private func fail(_ what: String) {
        failures += 1
        if failures <= 5 || failures % 500 == 0 {
            motionBlurLog.error("Motion blur: \(what, privacy: .public) (\(self.failures) so far)")
        }
    }

    /// A small copy of a frame, kept for a moment (playing, this frame is the next one's previous frame).
    private func small(_ picture: CIImage, as shot: Shot, context: CIContext) -> CVPixelBuffer? {
        if let kept = shots.first(where: { $0.0 == shot })?.1 { return kept }
        guard let buffer = shrink(picture, width: shot.width, height: shot.height, context: context) else { return nil }
        shots.append((shot, buffer))
        if shots.count > Self.keptShots { shots.removeFirst() }
        return buffer
    }

    /// The picture drawn small into a buffer of our own (the decoder's frames go back to it at once).
    private func shrink(_ picture: CIImage, width: Int, height: Int, context: CIContext) -> CVPixelBuffer? {
        let extent = picture.extent
        guard extent.width > 0, extent.height > 0, !extent.isInfinite else { return nil }
        let key = "\(width)x\(height)"
        if pools[key] == nil {
            // Only a few sizes are ever in use at once.
            if pools.count >= 4 { pools.removeAll() }
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool)
            pools[key] = pool
        }
        guard let pool = pools[key] else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        let fitted = picture
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
                .concatenating(CGAffineTransform(scaleX: CGFloat(width) / extent.width, y: CGFloat(height) / extent.height)),
                         highQualityDownsample: true)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.render(fitted.cropped(to: bounds), to: buffer, bounds: bounds, colorSpace: colorSpace)
        return buffer
    }
}

/// A small displacement map when Vision can't measure flow. Each tile compares a patch of
/// the current picture to nearby patches in the previous one. Sample at most 256×256 luma
/// values, even when rendering a large source. Vectors stay in the input buffer's pixels.
enum BlockMotion {
    static func field(now: CVPixelBuffer, before: CVPixelBuffer) -> CIImage? {
        let w = CVPixelBufferGetWidth(now), h = CVPixelBufferGetHeight(now)
        let step = max(1, (max(w, h) + 255) / 256)
        let width = w / step, height = h / step
        guard width > 0, height > 0 else { return nil }
        func luma(_ buffer: CVPixelBuffer) -> [Int]? {
            guard CVPixelBufferGetWidth(buffer) == w, CVPixelBufferGetHeight(buffer) == h,
                  CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
                  CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            guard let bytes = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let row = CVPixelBufferGetBytesPerRow(buffer)
            var values = [Int]()
            values.reserveCapacity(width * height)
            for y in 0..<height {
                for x in 0..<width {
                    let p = bytes + (y * row + x * 4) * step
                    values.append((Int(p[0]) + 2 * Int(p[1]) + Int(p[2])) / 4)
                }
            }
            return values
        }
        guard let current = luma(now), let previous = luma(before) else { return nil }
        let columns = (width + 7) / 8, rows = (height + 7) / 8
        var pixels: [SIMD4<Float>] = []
        for y in 0..<rows {
            for x in 0..<columns {
                let vector = displacement(current, previous, width: width, height: height,
                                          x: (2 * x + 1) * width / (2 * columns),
                                          y: (2 * y + 1) * height / (2 * rows))
                pixels.append(SIMD4(Float(vector.x * step), Float(vector.y * step), 0, 1))
            }
        }
        return CIImage(bitmapData: pixels.withUnsafeBufferPointer { Data(buffer: $0) },
                       bytesPerRow: columns * MemoryLayout<SIMD4<Float>>.stride,
                       size: CGSize(width: columns, height: rows), format: .RGBAf, colorSpace: nil)
    }

    static func displacement(_ now: [Int], _ before: [Int], width: Int, height: Int,
                             x: Int, y: Int) -> (x: Int, y: Int) {
        // Prefer stillness in flat regions and ignore minor codec noise.
        var score = Int.max
        var best = (x: 0, y: 0)
        func consider(_ dx: Int, _ dy: Int) {
            var cost = abs(dx) + abs(dy)
            for i in stride(from: max(0, y - 6), through: min(height - 1, y + 6), by: 2) {
                let shifted = min(height - 1, max(0, i + dy)) * width
                for j in stride(from: max(0, x - 6), through: min(width - 1, x + 6), by: 2) {
                    let other = shifted + min(width - 1, max(0, j + dx))
                    cost += max(0, abs(now[i * width + j] - before[other]) - 4)
                    if cost >= score { return }
                }
            }
            score = cost
            best = (dx, dy)
        }
        consider(0, 0)
        if score == 0 { return best }
        for dy in stride(from: -12, through: 12, by: 2) {
            for dx in stride(from: -12, through: 12, by: 2) { consider(dx, dy) }
        }
        let center = best
        for dy in (center.y - 1)...(center.y + 1) {
            for dx in (center.x - 1)...(center.x + 1) { consider(dx, dy) }
        }
        return best
    }
}
