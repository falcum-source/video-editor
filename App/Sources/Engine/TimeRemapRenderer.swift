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
    let loadID: UUID
    let mediaFrame: Time
    let mediaLength: Time
}

/// What the compositor needs to mix a slowed clip's frame with the next one (`Clip.slowMotionQuality`).
typealias SlowMotionBlend = ShiftedLane

enum TimeRemapRenderer {
    /// Longest piece where a ramp's speed changes, in project frames.
    static let stepFrames: Int64 = 2

    /// Puts a remapped clip (with `before` and `after` of handle) on a composition track. `reversedFrom` is the same
    /// kind of track of the file's reversed copy, if made. `video`: held frames are shown (for sound they are
    /// silent). False if nothing could be put there.
    static func insert(_ clip: Clip, before: Time, after: Time, mediaLength: Time, from: AVAssetTrack,
                       reversedFrom: AVAssetTrack?, into to: AVMutableCompositionTrack, video: Bool, frame: Time, hold: PictureHold,
                       requiredRange: TimeRange? = nil) -> Bool {
        if clip.reversed, reversedFrom == nil {
            return video ? insertSteppedReverse(clip, before: before, after: after, mediaLength: mediaLength, from: from,
                                                into: to, frame: frame, timing: hold) : false
        }
        let pieces = hold.pieces(clip, before: before, after: after, length: mediaLength,
                                step: Time(flicks: frame.flicks * stepFrames))
        return insert(pieces, from: from, reversedFrom: reversedFrom, into: to, video: video, requiredRange: requiredRange)
    }

    /// Puts pieces on a track, each stretched to its place on the timeline. They are in time order, so each one
    /// goes at the track's end (a gap before it, for a held frame left out of the sound, stays empty).
    static func insert(_ pieces: [RemapPiece], from: AVAssetTrack, reversedFrom: AVAssetTrack?,
                       into to: AVMutableCompositionTrack, video: Bool, requiredRange: TimeRange? = nil) -> Bool {
        var any = false
        for piece in pieces where piece.timeline.duration > .zero && piece.source.duration > .zero {
            if piece.hold && !video { continue }
            guard let file = piece.reversedFile ? reversedFrom : from,
                  (try? to.insertTimeRange(piece.source.cm, of: file, at: piece.timeline.start.cm)) != nil else {
                if piece.hold || requiredRange?.overlaps(piece.timeline) == true { return false }
                continue
            }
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
                                             from: AVAssetTrack, into to: AVMutableCompositionTrack, frame: Time,
                                             timing: PictureHold) -> Bool {
        let step = Time(flicks: frame.flicks * 4)
        var at = clip.start - before
        let end = clip.end + after
        var pieces: [RemapPiece] = []
        while at < end {
            let next = min(end, at + step)
            // The end of the frame on screen is the moment shown (reversed); its start is a frame earlier.
            let shown = clip.sourceTime(at: Time(flicks: (at.flicks + next.flicks) / 2))
            let first = max(.zero, timing.track?.start ?? .zero)
            let boundary = min(mediaLength, max(first + timing.limit, shown))
            guard let source = timing.source(at: boundary, within: TimeRange(start: .zero, end: boundary)) else {
                return false
            }
            pieces.append(RemapPiece(timeline: TimeRange(start: at, end: next), source: source,
                                     hold: true, reversedFile: false))
            at = next
        }
        return insert(pieces, from: from, reversedFrom: nil, into: to, video: true)
    }

    /// For a clip that plays slower than its media's frames somewhere and asks for blending or optical flow: the same
    /// pieces one media frame later, on a track of their own (one per lane, made when first needed), so the
    /// compositor has the next frame to mix with. nil when not needed or not possible.
    static func blendTrack(for clip: Clip, item: MediaItem, loadID: UUID, before: Time, after: Time, mediaLength: Time,
                           from: AVAssetTrack, reversedFrom: AVAssetTrack?, lane: inout AVMutableCompositionTrack?,
                           composition: AVMutableComposition, frame: Time, hold: PictureHold) -> SlowMotionBlend? {
        guard clip.slowMotionQuality != .frameSampling, !clip.freeze, clip.speedBounds.lowerBound < 1 else { return nil }
        return shiftedTrack(for: clip, item: item, loadID: loadID, byMediaFrames: 1, before: before, after: after, mediaLength: mediaLength,
                            from: from, reversedFrom: reversedFrom, lane: &lane, composition: composition, frame: frame, hold: hold)
    }

    /// For a clip whose motion blur measures the movement in its picture (`EffectRenderer.measuresFlow`): the same
    /// pieces one media frame earlier, on a track of their own, so every frame the compositor draws comes with the
    /// frame before it (paused, scrubbing and exporting alike). Before the media's first frame that track holds the
    /// first frame, so the clip's very first frame has no movement to blur. nil when not needed or not possible.
    static func previousFrameTrack(for clip: Clip, item: MediaItem, loadID: UUID, before: Time, after: Time, mediaLength: Time,
                                   from: AVAssetTrack, reversedFrom: AVAssetTrack?, lane: inout AVMutableCompositionTrack?,
                                   composition: AVMutableComposition, frame: Time, hold: PictureHold) -> ShiftedLane? {
        guard !clip.freeze, EffectRenderer.measuresFlow(clip.effects) else { return nil }
        return shiftedTrack(for: clip, item: item, loadID: loadID, byMediaFrames: -1, before: before, after: after, mediaLength: mediaLength,
                            from: from, reversedFrom: reversedFrom, lane: &lane, composition: composition, frame: frame, hold: hold)
    }

    /// The clip's pieces shifted by whole frames of its media in the order they play (1: the next frame, −1: the one
    /// before), put on `lane` (made when first needed). Where the shifted clip runs past the file, its edge frame is
    /// held (`Clip.remapPieces`).
    private static func shiftedTrack(for clip: Clip, item: MediaItem, loadID: UUID, byMediaFrames frames: Int64, before: Time,
                                     after: Time, mediaLength: Time, from: AVAssetTrack, reversedFrom: AVAssetTrack?,
                                     lane: inout AVMutableCompositionTrack?, composition: AVMutableComposition,
                                     frame: Time, hold: PictureHold) -> ShiftedLane? {
        if clip.reversed, reversedFrom == nil { return nil }
        let mediaFrame = item.frameRate?.frame ?? frame
        guard mediaFrame > .zero else { return nil }
        let by = Time(flicks: mediaFrame.flicks * frames)
        // Later in the file played: later in the original, earlier in it when reversed.
        var shifted = clip
        shifted.sourceStart = clip.reversed ? clip.sourceStart - by : clip.sourceStart + by
        let pieces = hold.pieces(shifted, before: before, after: after, length: mediaLength,
                                step: Time(flicks: frame.flicks * stepFrames))
        if lane == nil { lane = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) }
        guard let track = lane, insert(pieces, from: from, reversedFrom: reversedFrom, into: track, video: true) else { return nil }
        return ShiftedLane(track: track.trackID, loadID: loadID, mediaFrame: mediaFrame, mediaLength: mediaLength)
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
              mix > 0.01, clip.allowsInterpolation(at: time),
              let buffer = request.sourceFrame(byTrackID: blend.track) else { return picture }
        // Decoded as the frame before it was (an HLG or PQ frame in the pipelines that take HDR sources).
        let next = HDRRenderer.sourceImage(buffer, transfer: HDRRenderer.transfer(of: buffer)).oriented(orientation)
        guard next.extent == picture.extent else { return picture }
        if clip.slowMotionQuality == .opticalFlow {
            // Which frames of the file these are: the slowed clip shows the same pair for several frames in a row,
            // and the next pair starts with this one's second frame, so their small copies (and the motion
            // between them) are made once.
            let shown = clip.sourceTime(at: time)
            let file = clip.reversed ? blend.mediaLength - shown : shown
            let index = Int64((Double(file.flicks) / Double(blend.mediaFrame.flicks)).rounded(.down))
            let key = FlowFrameKey(media: clip.mediaID, loadID: blend.loadID, reversed: clip.reversed, frame: index,
                                   extentWidth: Int(picture.extent.width.rounded()),
                                   extentHeight: Int(picture.extent.height.rounded()),
                                   orientation: orientation.rawValue, context: ObjectIdentifier(context))
            // Right at a frame's edge the decoder may have taken the frame either side: made afresh there.
            let keys: (a: FlowFrameKey, b: FlowFrameKey)? = mix < 0.99 ? (a: key, b: key.next) : nil
            if let warped = flow(picture, next, mix: CGFloat(mix), context: context, keys: keys) { return warped }
        }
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
    /// made (then the frames are blended). `keys`: which frames of the file a and b are, so their small copies and
    /// the motion between them are reused (`flowCache`); nil: made afresh.
    static func flow(_ a: CIImage, _ b: CIImage, mix: CGFloat, context: CIContext,
                     keys: (a: FlowFrameKey, b: FlowFrameKey)? = nil) -> CIImage? {
        guard let kernel = flowKernel else { return nil }
        let extent = a.extent
        guard extent.width >= 32, extent.height >= 32, !extent.isInfinite else { return nil }
        let width = max(16, Int((extent.width / 8).rounded()) * 2), height = max(16, Int((extent.height / 8).rounded()) * 2)
        let field: CVPixelBuffer
        if let keys, let known = flowCache.field(keys.a, keys.b, width: width, height: height) {
            field = known
        } else {
            func small(_ image: CIImage, _ key: FlowFrameKey?) -> CVPixelBuffer? {
                if let key, let known = flowCache.small(key, width: width, height: height) { return known }
                guard let made = shrink(image, width: width, height: height, context: context) else { return nil }
                if let key { flowCache.keep(small: made, key, width: width, height: height) }
                return made
            }
            guard let smallA = small(a, keys?.a), let smallB = small(b, keys?.b) else { return nil }
            // The motion from a to b (as MotionTracker measures the motion from the frame before).
            let request = VNGenerateOpticalFlowRequest(targetedCVPixelBuffer: smallA, options: [:])
            request.computationAccuracy = .medium
            request.outputPixelFormat = kCVPixelFormatType_TwoComponent16Half
            guard (try? VNImageRequestHandler(cvPixelBuffer: smallB, options: [:]).perform([request])) != nil,
                  let made = request.results?.first?.pixelBuffer else { return nil }
            if let keys { flowCache.keep(field: made, keys.a, keys.b, width: width, height: height) }
            field = made
        }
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
    /// The last few small copies and motion fields, by source frame (`FlowFrameKey`).
    static let flowCache = FlowCache()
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

/// One frame of a file as optical-flow slow motion reads it: the media item, whether the reversed copy plays, the
/// frame's index in the file played (from the media's frame rate, as `Clip.slowMotionMix`), the decoded picture's
/// size and turn (a proxy's differs from the original's) and the drawing context (each pipeline has its own, and
/// decodes HDR frames its own way).
struct FlowFrameKey: Hashable, Sendable {
    var media: UUID
    /// Original, proxy or reverse file actually inserted on this lane.
    var loadID: UUID
    var reversed: Bool
    var frame: Int64
    var extentWidth: Int
    var extentHeight: Int
    var orientation: UInt32
    var context: ObjectIdentifier

    /// The frame after it in the file played.
    var next: FlowFrameKey {
        var k = self
        k.frame += 1
        return k
    }
}

/// The small copies of source frames optical-flow slow motion made last, and the motion fields between pairs, kept
/// a little while: a clip slowed to a quarter shows each pair of frames four times, and the next pair starts with
/// the second frame of this one. Least recently used goes first. Safe from several threads (the compositor draws
/// on several); what is kept is only read once made.
final class FlowCache: @unchecked Sendable {
    private struct SmallKey: Hashable { var frame: FlowFrameKey; var width: Int; var height: Int }
    private struct FieldKey: Hashable { var a: FlowFrameKey; var b: FlowFrameKey; var width: Int; var height: Int }

    private let lock = NSLock()
    private var smalls: [(key: SmallKey, buffer: CVPixelBuffer)] = []
    private var fields: [(key: FieldKey, buffer: CVPixelBuffer)] = []
    private let smallLimit: Int
    private let fieldLimit: Int

    init(smallLimit: Int = 6, fieldLimit: Int = 3) {
        self.smallLimit = smallLimit
        self.fieldLimit = fieldLimit
    }

    func small(_ key: FlowFrameKey, width: Int, height: Int) -> CVPixelBuffer? {
        lock.withLock { FlowCache.use(SmallKey(frame: key, width: width, height: height), in: &smalls) }
    }

    func keep(small buffer: CVPixelBuffer, _ key: FlowFrameKey, width: Int, height: Int) {
        lock.withLock { FlowCache.put(buffer, SmallKey(frame: key, width: width, height: height), in: &smalls, limit: smallLimit) }
    }

    func field(_ a: FlowFrameKey, _ b: FlowFrameKey, width: Int, height: Int) -> CVPixelBuffer? {
        lock.withLock { FlowCache.use(FieldKey(a: a, b: b, width: width, height: height), in: &fields) }
    }

    func keep(field buffer: CVPixelBuffer, _ a: FlowFrameKey, _ b: FlowFrameKey, width: Int, height: Int) {
        lock.withLock { FlowCache.put(buffer, FieldKey(a: a, b: b, width: width, height: height), in: &fields, limit: fieldLimit) }
    }

    /// Lets go of everything kept.
    func removeAll() {
        lock.withLock {
            smalls.removeAll()
            fields.removeAll()
        }
    }

    var count: (smalls: Int, fields: Int) { lock.withLock { (smalls.count, fields.count) } }

    /// The entry, moved to the end (most recently used).
    private static func use<K: Hashable>(_ key: K, in list: inout [(key: K, buffer: CVPixelBuffer)]) -> CVPixelBuffer? {
        guard let i = list.firstIndex(where: { $0.key == key }) else { return nil }
        let entry = list.remove(at: i)
        list.append(entry)
        return entry.buffer
    }

    private static func put<K: Hashable>(_ buffer: CVPixelBuffer, _ key: K, in list: inout [(key: K, buffer: CVPixelBuffer)],
                                         limit: Int) {
        list.removeAll { $0.key == key }
        list.append((key, buffer))
        if list.count > limit { list.removeFirst(list.count - limit) }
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
