import AVFoundation
import CoreImage
import EditorCore
import Vision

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

/// The optical flow of each video layer since the frame drawn just before it. Keeps a small copy of the last frame
/// of every composition track that has motion blur, and uses it only when it is the frame right before (playing
/// or exporting in order); after a jump there is none, and the content isn't blurred for that frame.
///
/// Only used on the compositor's queue: no locking.
final class MotionTracker {
    private struct Last {
        let clipID: UUID
        let time: Time
        let sourceTime: Time
        let quality: Int
        let buffer: CVPixelBuffer
    }

    private var last: [CMPersistentTrackID: Last] = [:]
    private var pools: [String: CVPixelBufferPool] = [:]
    private var touched: Set<CMPersistentTrackID> = []
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    /// The flow of `picture` (the track's frame at timeline `time`) since the previous frame, if that one was drawn.
    /// Quality 2 measures it at a quarter of the picture's size, 3 at half.
    func field(for picture: CIImage, track: CMPersistentTrackID, clip: Clip, time: Time, frame: Time,
               quality: Int, context: CIContext) -> MotionField? {
        touched.insert(track)
        let extent = picture.extent
        guard extent.width >= 16, extent.height >= 16, !extent.isInfinite else { return nil }
        let share: CGFloat = quality >= 3 ? 0.5 : 0.25
        let width = max(16, Int((extent.width * share / 2).rounded()) * 2)
        let height = max(16, Int((extent.height * share / 2).rounded()) * 2)
        guard let small = shrink(picture, width: width, height: height, context: context) else {
            last[track] = nil
            return nil
        }
        let sourceTime = clip.sourceTime(at: time)
        let previous = last[track]
        last[track] = Last(clipID: clip.id, time: time, sourceTime: sourceTime, quality: quality, buffer: small)

        guard let previous, previous.clipID == clip.id, previous.quality == quality,
              CVPixelBufferGetWidth(previous.buffer) == width, CVPixelBufferGetHeight(previous.buffer) == height
        else { return nil }
        // Only the frame right before, on the timeline and in the media.
        let half = frame.flicks / 2
        guard abs((time - previous.time - frame).flicks) <= half,
              abs((sourceTime - previous.sourceTime - frame.scaled(by: clip.speed)).flicks) <= half,
              sourceTime != previous.sourceTime else { return nil }

        let request = VNGenerateOpticalFlowRequest(targetedCVPixelBuffer: previous.buffer, options: [:])
        request.computationAccuracy = quality >= 3 ? .medium : .low
        request.outputPixelFormat = kCVPixelFormatType_TwoComponent16Half
        let handler = VNImageRequestHandler(cvPixelBuffer: small, options: [:])
        guard (try? handler.perform([request])) != nil, let flow = request.results?.first?.pixelBuffer else { return nil }

        let flowWidth = CGFloat(CVPixelBufferGetWidth(flow)), flowHeight = CGFloat(CVPixelBufferGetHeight(flow))
        guard flowWidth > 0, flowHeight > 0 else { return nil }
        // Raw numbers, not colours: no colour management.
        let image = CIImage(cvPixelBuffer: flow, options: [.colorSpace: NSNull()])
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: extent.width / flowWidth, y: extent.height / flowHeight)
                .concatenating(CGAffineTransform(translationX: extent.minX, y: extent.minY)))
        return MotionField(image: image, scale: extent.width / flowWidth)
    }

    /// Call after each frame: tracks that had no motion-blurred layer in it let go of their last frame.
    func endFrame() {
        for track in last.keys where !touched.contains(track) { last[track] = nil }
        touched.removeAll(keepingCapacity: true)
    }

    /// The picture drawn small into a buffer of our own (the decoder's frames go back to it at once).
    private func shrink(_ picture: CIImage, width: Int, height: Int, context: CIContext) -> CVPixelBuffer? {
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
        let extent = picture.extent
        let fitted = picture
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
                .concatenating(CGAffineTransform(scaleX: CGFloat(width) / extent.width, y: CGFloat(height) / extent.height)),
                         highQualityDownsample: true)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.render(fitted.cropped(to: bounds), to: buffer, bounds: bounds, colorSpace: colorSpace)
        return buffer
    }
}
