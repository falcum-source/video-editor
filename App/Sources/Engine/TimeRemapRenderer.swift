import AVFoundation
import CoreImage
import EditorCore
import Vision

// Speed ramps, reverse and freeze frames in the composition (Core: TimeRemap.swift).
//
// AVMutableComposition can only stretch a time range evenly (`scaleTimeRange`), so a clip whose time is remapped is
// put on its lane as many short pieces (`Clip.remapPieces`): one per couple of frames where a ramp's speed changes,
// one for each steady stretch. Its sound gets the same pieces, so picture and sound stay together; the mix's
// time-pitch algorithm (.spectral, set on the audio mix, the player item and the export) keeps the pitch.
// A reversed clip plays from a reversed copy of its file (ReverseProxy.swift); until that copy is made its picture
// steps backwards through held frames of the original, and it is silent.

/// A composition track that plays a clip shifted by one frame of its media: one frame ahead for smooth slow motion
/// (`SlowMotionBlend`), one frame behind for motion blur's optical flow (`FrameLayer.previous`).
struct ShiftedLane {
    /// The composition track that plays the shifted clip.
    let track: CMPersistentTrackID
    let mediaFrame: Time
    let mediaLength: Time
}

/// What the compositor needs to mix a slowed clip's frame with the next one (`Clip.slowMotionQuality`).
typealias SlowMotionBlend = ShiftedLane

enum TimeRemapRenderer {
    /// Longest piece where a ramp's speed changes, in project frames.
    static let stepFrames: Int64 = 2
    /// How long one held frame is taken from the file (as the builder's edge handles).
    static let holdFrame = Time(seconds: 1.0 / 60)

    /// Puts a remapped clip (with `before` and `after` of handle) on a composition track. `reversedFrom` is the same
    /// kind of track of the file's reversed copy, if made. `video`: held frames are shown (for sound they are
    /// silent). False if nothing could be put there.
    static func insert(_ clip: Clip, before: Time, after: Time, mediaLength: Time, from: AVAssetTrack,
                       reversedFrom: AVAssetTrack?, into to: AVMutableCompositionTrack, video: Bool, frame: Time) -> Bool {
        if clip.reversed, reversedFrom == nil {
            return video ? insertSteppedReverse(clip, before: before, after: after, mediaLength: mediaLength, from: from,
                                                into: to, frame: frame) : false
        }
        let pieces = clip.remapPieces(before: before, after: after, mediaLength: mediaLength,
                                      step: Time(flicks: frame.flicks * stepFrames), holdFrame: holdFrame)
        return insert(pieces, from: from, reversedFrom: reversedFrom, into: to, video: video)
    }

    /// Puts pieces on a track, each stretched to its place on the timeline. They are in time order, so each one
    /// goes at the track's end (a gap before it, for a held frame left out of the sound, stays empty).
    static func insert(_ pieces: [RemapPiece], from: AVAssetTrack, reversedFrom: AVAssetTrack?,
                       into to: AVMutableCompositionTrack, video: Bool) -> Bool {
        var any = false
        for piece in pieces where piece.timeline.duration > .zero && piece.source.duration > .zero {
            if piece.hold && !video { continue }
            guard let file = piece.reversedFile ? reversedFrom : from else { continue }
            guard (try? to.insertTimeRange(piece.source.cm, of: file, at: piece.timeline.start.cm)) != nil else { continue }
            if piece.source.duration != piece.timeline.duration {
                to.scaleTimeRange(CMTimeRange(start: piece.timeline.start.cm, duration: piece.source.duration.cm),
                                  toDuration: piece.timeline.duration.cm)
            }
            any = true
        }
        return any
    }

    /// A reversed clip whose reversed copy isn't ready: every few frames, the original's frame for that moment,
    /// held. Choppy but in the right place, so the edit can be seen at once.
    private static func insertSteppedReverse(_ clip: Clip, before: Time, after: Time, mediaLength: Time,
                                             from: AVAssetTrack, into to: AVMutableCompositionTrack, frame: Time) -> Bool {
        let step = Time(flicks: frame.flicks * 4)
        let hold = min(holdFrame, mediaLength)
        var at = clip.start - before
        let end = clip.end + after
        var pieces: [RemapPiece] = []
        while at < end {
            let next = min(end, at + step)
            // The end of the frame on screen is the moment shown (reversed); its start is a frame earlier.
            let shown = clip.sourceTime(at: Time(flicks: (at.flicks + next.flicks) / 2)) - hold
            let source = min(max(.zero, shown), mediaLength - hold)
            pieces.append(RemapPiece(timeline: TimeRange(start: at, end: next), source: TimeRange(start: source, duration: hold),
                                     hold: true, reversedFile: false))
            at = next
        }
        return insert(pieces, from: from, reversedFrom: nil, into: to, video: true)
    }

    /// For a clip that plays slower than its media's frames somewhere and asks for blending or optical flow: the same
    /// pieces one media frame later, on a track of their own (one per lane, made when first needed), so the
    /// compositor has the next frame to mix with. nil when not needed or not possible.
    static func blendTrack(for clip: Clip, item: MediaItem, before: Time, after: Time, mediaLength: Time,
                           from: AVAssetTrack, reversedFrom: AVAssetTrack?, lane: inout AVMutableCompositionTrack?,
                           composition: AVMutableComposition, frame: Time) -> SlowMotionBlend? {
        guard clip.slowMotionQuality != .frameSampling, !clip.freeze, clip.speedBounds.lowerBound < 1 else { return nil }
        return shiftedTrack(for: clip, item: item, byMediaFrames: 1, before: before, after: after, mediaLength: mediaLength,
                            from: from, reversedFrom: reversedFrom, lane: &lane, composition: composition, frame: frame)
    }

    /// For a clip whose motion blur measures the movement in its picture (`EffectRenderer.measuresFlow`): the same
    /// pieces one media frame earlier, on a track of their own, so every frame the compositor draws comes with the
    /// frame before it (paused, scrubbing and exporting alike). Before the media's first frame that track holds the
    /// first frame, so the clip's very first frame has no movement to blur. nil when not needed or not possible.
    static func previousFrameTrack(for clip: Clip, item: MediaItem, before: Time, after: Time, mediaLength: Time,
                                   from: AVAssetTrack, reversedFrom: AVAssetTrack?, lane: inout AVMutableCompositionTrack?,
                                   composition: AVMutableComposition, frame: Time) -> ShiftedLane? {
        guard !clip.freeze, EffectRenderer.measuresFlow(clip.effects) else { return nil }
        return shiftedTrack(for: clip, item: item, byMediaFrames: -1, before: before, after: after, mediaLength: mediaLength,
                            from: from, reversedFrom: reversedFrom, lane: &lane, composition: composition, frame: frame)
    }

    /// The clip's pieces shifted by whole frames of its media in the order they play (1: the next frame, −1: the one
    /// before), put on `lane` (made when first needed). Where the shifted clip runs past the file, its edge frame is
    /// held (`Clip.remapPieces`).
    private static func shiftedTrack(for clip: Clip, item: MediaItem, byMediaFrames frames: Int64, before: Time,
                                     after: Time, mediaLength: Time, from: AVAssetTrack, reversedFrom: AVAssetTrack?,
                                     lane: inout AVMutableCompositionTrack?, composition: AVMutableComposition,
                                     frame: Time) -> ShiftedLane? {
        if clip.reversed, reversedFrom == nil { return nil }
        let mediaFrame = item.frameRate?.frame ?? frame
        guard mediaFrame > .zero else { return nil }
        let by = Time(flicks: mediaFrame.flicks * frames)
        // Later in the file played: later in the original, earlier in it when reversed.
        var shifted = clip
        shifted.sourceStart = clip.reversed ? clip.sourceStart - by : clip.sourceStart + by
        let pieces = shifted.remapPieces(before: before, after: after, mediaLength: mediaLength,
                                         step: Time(flicks: frame.flicks * stepFrames), holdFrame: holdFrame)
        if lane == nil { lane = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) }
        guard let track = lane, insert(pieces, from: from, reversedFrom: reversedFrom, into: track, video: true) else { return nil }
        return ShiftedLane(track: track.trackID, mediaFrame: mediaFrame, mediaLength: mediaLength)
    }
}

/// Mixing a slowed clip's frame with the next one: frame blending, or optical flow (the in-between picture made by
/// moving both frames along their motion, Vision's optical flow as motion blur uses it).
enum SlowMotion {
    /// The picture of a layer at a time: its frame (`picture`) mixed with the next one where the clip asks.
    static func picture(_ picture: CIImage, layer: FrameLayer, blend: SlowMotionBlend, orientation: CGImagePropertyOrientation,
                        request: AVAsynchronousVideoCompositionRequest, at time: Time, context: CIContext) -> CIImage {
        let clip = layer.clip
        guard let mix = clip.slowMotionMix(at: time, mediaFrame: blend.mediaFrame, mediaLength: blend.mediaLength),
              mix > 0.01, let buffer = request.sourceFrame(byTrackID: blend.track) else { return picture }
        // Decoded as the frame before it was (an HLG or PQ frame in the pipelines that take HDR sources).
        let next = HDRRenderer.sourceImage(buffer, transfer: HDRRenderer.transfer(of: buffer)).oriented(orientation)
        guard next.extent == picture.extent else { return picture }
        if clip.slowMotionQuality == .opticalFlow,
           let warped = flow(picture, next, mix: CGFloat(mix), context: context) { return warped }
        return mixFrames(picture, next, mix: CGFloat(mix))
    }

    /// a × (1 − mix) + b × mix.
    static func mixFrames(_ a: CIImage, _ b: CIImage, mix: CGFloat) -> CIImage {
        let faded = b.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: mix)])
        return faded.composited(over: a).cropped(to: a.extent)
    }

    private static let flowKernel: CIKernel? = EffectRenderer.kernel("flowInterpolate") {
        try CIKernel(functionName: $0, fromMetalLibraryData: $1)
    }

    /// The moment `mix` of the way from a to b, made by optical flow at a quarter of the size. nil if it can't be
    /// made (then the frames are blended).
    static func flow(_ a: CIImage, _ b: CIImage, mix: CGFloat, context: CIContext) -> CIImage? {
        guard let kernel = flowKernel else { return nil }
        let extent = a.extent
        guard extent.width >= 32, extent.height >= 32, !extent.isInfinite else { return nil }
        let width = max(16, Int((extent.width / 8).rounded()) * 2), height = max(16, Int((extent.height / 8).rounded()) * 2)
        guard let smallA = shrink(a, width: width, height: height, context: context),
              let smallB = shrink(b, width: width, height: height, context: context) else { return nil }
        // The motion from a to b (as MotionTracker measures the motion from the frame before).
        let request = VNGenerateOpticalFlowRequest(targetedCVPixelBuffer: smallA, options: [:])
        request.computationAccuracy = .medium
        request.outputPixelFormat = kCVPixelFormatType_TwoComponent16Half
        guard (try? VNImageRequestHandler(cvPixelBuffer: smallB, options: [:]).perform([request])) != nil,
              let field = request.results?.first?.pixelBuffer else { return nil }
        let fw = CGFloat(CVPixelBufferGetWidth(field)), fh = CGFloat(CVPixelBufferGetHeight(field))
        guard fw > 0, fh > 0 else { return nil }
        let flow = CIImage(cvPixelBuffer: field, options: [.colorSpace: NSNull()])
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: extent.width / fw, y: extent.height / fh)
                .concatenating(CGAffineTransform(translationX: extent.minX, y: extent.minY)))
        let reach = max(extent.width, extent.height) * 0.2
        let out = kernel.apply(extent: extent, roiCallback: { index, rect in
            index == 2 ? rect.insetBy(dx: -2, dy: -2) : rect.insetBy(dx: -reach, dy: -reach)
        }, arguments: [a.clampedToExtent(), b.clampedToExtent(), flow, extent.width / fw, mix, reach])
        return out?.cropped(to: extent)
    }

    /// The small copies Vision reads, from pools by size: optical-flow slow motion makes two of them every frame,
    /// and a new IOSurface-backed buffer each time is slow to make and to free.
    private static let pools = PixelBufferPools()
    private static let shrinkSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private static func shrink(_ picture: CIImage, width: Int, height: Int, context: CIContext) -> CVPixelBuffer? {
        guard let buffer = pools.buffer(width: width, height: height) else { return nil }
        let extent = picture.extent
        let fitted = picture.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
            .concatenating(CGAffineTransform(scaleX: CGFloat(width) / extent.width, y: CGFloat(height) / extent.height)),
                                         highQualityDownsample: true)
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.render(fitted.cropped(to: bounds), to: buffer, bounds: bounds, colorSpace: shrinkSpace)
        return buffer
    }
}

/// BGRA pixel buffers (Metal and IOSurface backed) from one pool per size, safe from several threads. Only a few
/// sizes are kept: a new size beyond that starts again.
final class PixelBufferPools: @unchecked Sendable {
    private let lock = NSLock()
    private var pools: [Int: CVPixelBufferPool] = [:]
    private let limit: Int

    init(limit: Int = 4) { self.limit = limit }

    func buffer(width: Int, height: Int) -> CVPixelBuffer? {
        guard width > 0, height > 0 else { return nil }
        let pool: CVPixelBufferPool? = lock.withLock {
            let key = width << 32 | height
            if let made = pools[key] { return made }
            if pools.count >= limit { pools.removeAll() }
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            var made: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &made)
            pools[key] = made
            return made
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess else { return nil }
        return buffer
    }
}
