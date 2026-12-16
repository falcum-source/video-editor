import AVFoundation
import CoreImage
import EditorCore
import ImageIO
import Metal
import UIKit

/// One picture drawn in a frame: a video track's current frame, a still picture or a title.
struct FrameLayer {
    enum Source {
        case track(CMPersistentTrackID, orientation: CGImagePropertyOrientation)
        case still(URL, ticket: StillTicket = StillTicket())
        case title(TitleContent)
        /// A moving picture (an animated GIF, APNG or WebP): its frame at the clip's own time (AnimatedImages.swift).
        case animated(URL, StillAnimation, ticket: StillTicket = StillTicket())
        /// A graphic: its shapes, with the title's words (or its counter) over them (GraphicRenderer.swift).
        case graphic(GraphicContent, TitleContent?)
        /// An adjustment layer: its picture is everything drawn under it (Compositor+Nesting.swift).
        case adjustment
        /// A compound clip: its content's layers, drawn together first (Compositor+Nesting.swift).
        case nested([FrameLayer])
    }
    var source: Source
    /// The clip as it is on the timeline: where it is, its settings and their keyframes, its colour and effects.
    /// Its start, sourceStart and speed turn a timeline time into the media's own (`clip.sourceTime(at:)`).
    var clip: Clip
    var transition: RenderSegment.LayerTransition? = nil
    /// The picture's width at one file pixel per frame pixel, in frame widths, for `FitMode.original` (0: unknown,
    /// drawn as `.fit`).
    var original: CGFloat = 0
    /// For a slowed clip mixed with its next frame (`Clip.slowMotionQuality`): where that frame comes from.
    var blend: SlowMotionBlend? = nil
    /// For a clip whose motion blur measures the movement in its picture: the track that plays it one media frame
    /// behind, so the movement is measured between two frames of the same request (CompositionBuilder).
    var previous: ShiftedLane? = nil
    /// Identity of the picture used by Remove Background. Zero disables mask reuse.
    var maskInputs: SubjectMaskInputs? = nil
    var maskSource: Int { maskInputs?.source ?? 0 }
    var redactions: RedactionWindows? = nil

    /// Animated placements happen after effects, so they can reuse the
    /// original photo's first segmentation. A stabiliser changes its input.
    var unchangedPhoto: Bool {
        guard case .still = source, clip.stabilization == nil else { return false }
        return clip.effects.first(where: \.enabled)?.kind == .removeBackground
    }

    /// AVFoundation may reuse the last render for repeated input buffers unless we
    /// ask it to draw again. Even a single still photo can change between frames.
    var containsTweening: Bool {
        if transition != nil || blend != nil || clip.stabilization != nil
            || clip.fadeIn > .zero || clip.fadeOut > .zero { return true }
        if ClipProperty.allCases.contains(where: { $0 != .volume && clip.keyframes[$0].count > 1 }) { return true }
        if clip.color.keyframes.values.contains(where: { $0.count > 1 })
            || (clip.color.lut?.intensityKeyframes.count ?? 0) > 1 { return true }
        for effect in clip.effects where effect.enabled {
            // These use the source clock even when every slider stays fixed.
            switch effect.kind {
            case .filmGrain, .cameraShake, .glitch, .zoomPunch, .flash, .vhs: return true
            default: break
            }
            if effect.parameters.values.contains(where: { $0.keyframes.count > 1 }) { return true }
        }
        for mask in clip.masks {
            if MaskParameter.allCases.contains(where: { mask[$0].keyframes.count > 1 }) { return true }
        }
        switch source {
        case .track, .still, .adjustment: return false
        case .animated(_, let animation, _): return animation.frameDurations.count > 1
        case .title(let title): return title.isAnimated
        case .graphic(let graphic, let title):
            if title?.isAnimated == true || (title != nil && graphic.counter != nil) { return true }
            return graphic.shapes.contains { shape in
                shape.revealFollowsClip || shape.parameters.values.contains(where: { $0.keyframes.count > 1 })
            }
        case .nested(let layers): return layers.contains(where: \.containsTweening)
        }
    }

    /// How much of the layer shows at a time: its (animated) opacity, faded in and out.
    func strength(at time: Time) -> Double {
        var a = clip.opacity(at: time)
        let range = clip.range, fadeIn = clip.fadeIn, fadeOut = clip.fadeOut
        if fadeIn > .zero, time < range.start + fadeIn {
            a *= min(max(Double((time - range.start).flicks) / Double(fadeIn.flicks), 0), 1)
        }
        if fadeOut > .zero, time > range.end - fadeOut {
            a *= min(max(Double((range.end - time).flicks) / Double(fadeOut.flicks), 0), 1)
        }
        return a
    }
}

/// What the compositor draws during one stretch of the timeline (one render segment).
final class FrameInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening: Bool
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    /// Lowest first.
    let layers: [FrameLayer]
    let plain: PlainPlayback?
    /// One frame of the project, for motion blur's shutter.
    let frame: Time
    /// Drawn for export (or a thumbnail), not the preview: slow effects use their best quality.
    let finalQuality: Bool

    /// A plain, continuous recording may repeat one decoded picture over
    /// several project ticks. Never used for time mapping or drawing.
    let sourceFrame: Time?

    init(timeRange: CMTimeRange, layers: [FrameLayer], frame: Time, filler: CMPersistentTrackID,
         finalQuality: Bool = false, sourceFrame: Time? = nil) {
        self.timeRange = timeRange
        self.layers = layers
        let tweens = layers.contains(where: \.containsTweening)
        containsTweening = tweens
        if !tweens, layers.count == 1, let layer = layers.first, layer.transition == nil,
           layer.blend == nil, layer.previous == nil, case .track(let track, let orientation) = layer.source {
            plain = PlainPlayback(layer.clip, track: track, orientation: orientation.rawValue, original: layer.original)
        } else {
            plain = nil
        }
        self.sourceFrame = plain != nil && !finalQuality ? sourceFrame : nil
        self.frame = frame
        self.finalQuality = finalQuality
        // Nested layers' tracks too.
        var ids = Array(Set(layers.flatMap(\.trackIDs))).sorted()
        // A frame with no video in it (a gap, or only pictures) still needs a track to be drawn at all.
        if ids.isEmpty, filler != kCMPersistentTrackID_Invalid { ids = [filler] }
        // Without the filler: nil ("every track"), never track 0, which no composition has.
        requiredSourceTrackIDs = ids.isEmpty ? nil : ids.map { NSNumber(value: $0) }
    }
}

/// Both queues are serial. The lock orders submissions against invalidations,
/// including the handoff from AVFoundation to the drawing queue.
final class CompositionRequests: @unchecked Sendable {
    private let drawing = DispatchQueue(label: "editor.compositor", qos: .userInteractive)
    let finisher = DispatchQueue(label: "editor.compositor.finish", qos: .userInteractive)
    private let ownQueue = DispatchSpecificKey<Bool>()
    private let lock = NSLock()
    private var generation = 0

    init() {
        drawing.setSpecific(key: ownQueue, value: true)
        finisher.setSpecific(key: ownQueue, value: true)
    }

    func submit(_ draw: @escaping @Sendable (Int) -> Void) {
        lock.withLock {
            let asked = generation
            drawing.async { draw(asked) }
        }
    }

    func isCurrent(_ asked: Int) -> Bool {
        lock.withLock { generation == asked }
    }

    func cancel() {
        // Finishing a request may synchronously trigger another cancellation.
        // Neither queue can wait on itself or the other half of the pipeline.
        let reentrant = DispatchQueue.getSpecific(key: ownQueue) != nil
        let drained = DispatchSemaphore(value: 0)
        lock.withLock {
            generation &+= 1
            guard !reentrant else { return }
            // Finish all earlier submissions, without also waiting on a new seek.
            drawing.async { [finisher] in
                finisher.async { drained.signal() }
            }
        }
        if !reentrant { drained.wait() }
    }
}

/// Draws every frame of the preview and the export: the layers of the frame's instruction, lowest first, on the
/// graphics chip (Core Image on Metal).
///
/// This class draws SDR as it always has (`ColorPipeline.sdr`); its subclasses below draw the other colour
/// pipelines (HDR.swift, HDRRenderer.swift). AVFoundation makes the compositor from its class alone, so the
/// pipeline is the class's (`compositorClass(for:)`).
class Compositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    /// What this class of compositor draws.
    class var pipeline: ColorPipeline { .sdr }
    var pipeline: ColorPipeline { type(of: self).pipeline }

    /// The compositor class for a pipeline.
    static func compositorClass(for pipeline: ColorPipeline) -> AVVideoCompositing.Type {
        switch pipeline {
        case .sdr: return Compositor.self
        case .sdrToneMapped: return ToneMappingCompositor.self
        case .hdr(.pq): return PQCompositor.self
        case .hdr: return HLGCompositor.self
        }
    }

    // `any Sendable` values: that is how the iOS 18 and later SDKs declare these two.
    // Sources come as the decoders make them (4:2:0 in two planes, video or full range), so AVFoundation doesn't
    // convert every frame before Core Image reads it; Core Image reads both directly on the graphics chip.
    private static let sdrSourceAttributes: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                                     kCVPixelFormatType_420YpCbCr8BiPlanarFullRange],
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    /// HDR sources as recorded: 10-bit as well.
    private static let hdrSourceAttributes: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: HDRRenderer.sourceFormats,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    var sourcePixelBufferAttributes: [String: any Sendable]? {
        pipeline.takesHDRSources ? Compositor.hdrSourceAttributes : Compositor.sdrSourceAttributes
    }
    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [
            kCVPixelBufferPixelFormatTypeKey as String: pipeline.isHDR ? HDRRenderer.renderFormat : kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
    }
    /// SDR: false, AVFoundation hands over every source in Rec. 709 (the video composition says so), the colour
    /// space the compositor draws in, so nothing is converted twice; HDR clips are brought down by the system.
    /// The other pipelines take every source as recorded, HDR included, and convert it themselves.
    var supportsWideColorSourceFrames: Bool { pipeline.takesHDRSources }
    var supportsHDRSourceFrames: Bool { pipeline.takesHDRSources }

    /// Hands a frame that needs no drawing (`passthroughFrame`) on as it is. A switch in case a device ever shows
    /// such frames wrongly. Off until checked on a device: the source buffer is 420v/420f while the render context
    /// asks for BGRA, and a wrong guess there would break every plain frame.
    static let passesFramesThrough = false
    /// Frames drawn at once (encoded and waiting for the graphics chip), so the next frame is prepared while the
    /// chip draws the last one.
    static let framesInFlight = 3

    private let requests = CompositionRequests()
    /// The Core Image contexts every compositor draws with, made once. AVFoundation makes a new compositor for
    /// every video composition it is given, and the preview is given one up to 30 times a second while a slider
    /// is dragged (`PlayerEngine.update`): a context of its own each time cost its setup and threw away Core
    /// Image's compiled kernels and textures. Two, so the export's and render cache's frames (`finalQuality`)
    /// go to the graphics chip on their own queue and never wait in line in front of the preview's.
    /// Contexts are safe to use from several threads at once.
    static let previewContext = Compositor.makeContext()
    static let finalContext = Compositor.makeContext()
    /// The same for the pipelines that take HDR sources: linear BT.2020 in 16-bit floating point, so highlights
    /// above white and 10-bit sources keep their values. Made when first used (SDR projects never make them).
    static let hdrPreviewContext = Compositor.makeContext(hdr: true)
    static let hdrFinalContext = Compositor.makeContext(hdr: true)
    private static func makeContext(hdr: Bool = false) -> CIContext {
        var options: [CIContextOption: Any] = [.cacheIntermediates: false]
        if hdr {
            options[.workingColorSpace] = HDRRenderer.linear2020
            options[.workingFormat] = NSNumber(value: CIFormat.RGBAh.rawValue)
        }
        if let device = MTLCreateSystemDefaultDevice() { return CIContext(mtlDevice: device, options: options) }
        return CIContext(options: options)
    }
    /// The context an instruction's frames are drawn with, in a pipeline.
    static func context(for instruction: FrameInstruction, pipeline: ColorPipeline = .sdr) -> CIContext {
        if pipeline.takesHDRSources { return instruction.finalQuality ? hdrFinalContext : hdrPreviewContext }
        return instruction.finalQuality ? finalContext : previewContext
    }
    private let colorSpace = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
    private let lock = NSLock()
    /// Optical flow for motion blur (small copies of frames and flows measured lately). Only touched on the drawing queue.
    private let motion = MotionTracker()
    private let inFlight = DispatchSemaphore(value: Compositor.framesInFlight)
    /// Frame times for the playback overlay (`PlayerEngine.stats`).
    let stats = RenderStats()
    /// Takes drawn frames for the colour scopes while a scope panel is open (`EditorModel.showScopes`).
    var scopeTap: ScopeTap? {
        get { lock.withLock { tap } }
        set { lock.withLock { tap = newValue } }
    }
    private var tap: ScopeTap?

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        let began = ProcessInfo.processInfo.systemUptime
        requests.submit { asked in
            if !self.requests.isCurrent(asked) { request.finishCancelledRequest(); return }
            guard let instruction = request.videoCompositionInstruction as? FrameInstruction else {
                request.finish(with: NSError(domain: "Editor.Compositor", code: 1))
                return
            }
            let size = request.renderContext.size
            let time = Time(request.compositionTime)
            let pipeline = self.pipeline
            let context = Compositor.context(for: instruction, pipeline: pipeline)
            self.stats.asked(time, frame: instruction.frame, sourceFrame: instruction.sourceFrame, began: began)
            if Compositor.passesFramesThrough, pipeline == .sdr, let source = Compositor.passthroughFrame(instruction, request: request, at: time) {
                // Through the finisher, so frames are handed back in the order they were asked for.
                self.requests.finisher.async {
                    guard self.requests.isCurrent(asked) else { request.finishCancelledRequest(); return }
                    request.finish(withComposedVideoFrame: source)
                    self.stats.drew(time, seconds: ProcessInfo.processInfo.systemUptime - began, began: began)
                    self.scopeTap?.offer(source, context: context)
                }
                return
            }
            // At most a few frames wait for the graphics chip; beyond that, preparing more only uses memory.
            self.inFlight.wait()
            guard self.requests.isCurrent(asked) else {
                self.inFlight.signal()
                request.finishCancelledRequest()
                return
            }
            guard let output = request.renderContext.newPixelBuffer() else {
                self.inFlight.signal()
                request.finish(with: NSError(domain: "Editor.Compositor", code: 1))
                return
            }
            let frame = CGRect(origin: .zero, size: size)
            let composed = self.compose(instruction, request: request, size: size, at: time, asked: asked, context: context)
            guard var image = composed, self.requests.isCurrent(asked) else {
                self.inFlight.signal()
                request.finishCancelledRequest()
                return
            }
            let destination = CIRenderDestination(pixelBuffer: output)
            if case .hdr(let transfer) = pipeline {
                // Encoded by the app's kernel and written as they are (HDRRenderer.swift).
                image = HDRRenderer.encode(image, transfer)
                destination.colorSpace = nil
                HDRRenderer.tag(output, transfer)
            } else {
                destination.colorSpace = self.colorSpace
            }
            let task: CIRenderTask
            do {
                // Only encodes the drawing for the graphics chip; it runs while this queue goes on to the next frame.
                task = try context.startTask(toRender: image.cropped(to: frame), from: frame, to: destination, at: .zero)
            } catch {
                self.inFlight.signal()
                if self.requests.isCurrent(asked) { request.finish(with: error) }
                else { request.finishCancelledRequest() }
                return
            }
            self.requests.finisher.async {
                defer { self.inFlight.signal() }
                do {
                    // Wait for the GPU to release the destination even after cancellation.
                    _ = try task.waitUntilCompleted()
                    guard self.requests.isCurrent(asked) else { request.finishCancelledRequest(); return }
                    request.finish(withComposedVideoFrame: output)
                    self.stats.drew(time, seconds: ProcessInfo.processInfo.systemUptime - began, began: began)
                    self.scopeTap?.offer(output, context: context)
                } catch {
                    if self.requests.isCurrent(asked) { request.finish(with: error) }
                    else { request.finishCancelledRequest() }
                }
            }
        }
    }

    /// The frame's layers drawn over black. nil when a cancel came in meanwhile.
    private func compose(_ instruction: FrameInstruction, request: AVAsynchronousVideoCompositionRequest, size: CGSize,
                         at time: Time, asked: Int, context: CIContext) -> CIImage? {
        let frame = CGRect(origin: .zero, size: size)
        lazy var image = CIImage(color: .black).cropped(to: frame)
        // One plain clip: only sized to the frame, and over black only where it doesn't cover it.
        if let layer = Compositor.plainLayer(instruction, at: time) {
            guard let picture = self.picture(for: layer, preview: !instruction.finalQuality, request: request,
                                             fitting: size, at: time, context: context) else {
                return image
            }
            let transform = instruction.plain?.transform ?? layer.clip.transform(at: time)
            let placed = Compositor.place(picture, in: size, transform, original: layer.original)
            return placed.extent.contains(frame) ? placed : placed.composited(over: image)
        }
        return draw(instruction.layers, over: image, instruction: instruction, request: request, size: size, at: time,
                    asked: asked, context: context)
    }

    /// Layers drawn over an image, lowest first. nil when a cancel came in meanwhile.
    private func draw(_ layers: [FrameLayer], over base: CIImage, instruction: FrameInstruction,
              request: AVAsynchronousVideoCompositionRequest, size: CGSize, at time: Time, asked: Int,
              context ciContext: CIContext) -> CIImage? {
        var image = base
        // One frame of what is drawn (an export can be at another rate than the project): motion blur's shutter is
        // a share of it.
        let drawnFrame = Time(request.renderContext.videoComposition.frameDuration)
        let outputFrame = drawnFrame > .zero ? drawnFrame : instruction.frame
        for layer in layers {
            // Effects can make a frame slow (optical flow): a seek in the meantime drops it sooner.
            if !self.requests.isCurrent(asked) { return nil }
            let clip = layer.clip
            var strength = layer.strength(at: time)
            // A dip shows the outgoing clip in its first half and the incoming one in its second.
            var dip: (CIColor, Double)?
            var wipe: CGRect?
            /// The newer transitions, drawn once the picture is placed (TransitionRenderer).
            var moving: (RenderSegment.LayerTransition, Double)?
            if let t = layer.transition {
                let p = t.easedProgress(at: time)
                switch t.kind {
                case .crossDissolve:
                    if t.role == .incoming { strength *= p }
                case .dipToBlack, .dipToWhite:
                    if (t.role == .outgoing) != (p < 0.5) { continue }
                    dip = (t.kind == .dipToBlack ? .black : .white, 1 - abs(2 * p - 1))
                case .wipeLeft:
                    if t.role == .incoming { wipe = CGRect(x: size.width * (1 - p), y: 0, width: size.width * p, height: size.height) }
                case .wipeRight:
                    if t.role == .incoming { wipe = CGRect(x: 0, y: 0, width: size.width * p, height: size.height) }
                default:
                    moving = (t, p)
                }
            }
            guard strength > 0.001 else { continue }
            let found: CIImage?
            var maskSource = layer.maskSource
            switch layer.source {
            case .still(let url, let ticket):
                let side = StillDecode.side(canvas: Int(max(size.width, size.height)), budget: CacheBudget.device.stills,
                                            finalQuality: instruction.finalQuality)
                guard let still = StillCache.shared.frame(url, side: side, ticket: ticket) else { continue }
                found = still.bitmap
                if maskSource != 0 {
                    var hasher = Hasher()
                    hasher.combine(maskSource)
                    hasher.combine(still.revision)
                    maskSource = hasher.finalize()
                }
            case .adjustment:
                // What is drawn so far is its picture.
                found = image
            case .nested(let inner):
                // The content drawn on its own, over nothing; the compound clip's settings then apply to it.
                let clear = CIImage(color: .clear).cropped(to: CGRect(origin: .zero, size: size))
                guard let drawn = draw(inner, over: clear, instruction: instruction, request: request, size: size,
                                       at: time, asked: asked, context: ciContext) else { return nil }
                found = drawn
            default:
                found = self.picture(for: layer, preview: !instruction.finalQuality, request: request,
                                     fitting: size, at: time, context: ciContext)
            }
            guard var picture = found else { continue }
            // Effects and their keyframes run on the media's own time.
            let sourceTime = clip.sourceTime(at: time)
            let masks = layer.redactions?.candidates(in: clip.masks, at: sourceTime) ?? clip.masks
            // Steadied first, so effects, masks and tracking all see the stabilised picture.
            picture = AnalysisRenderer.stabilize(picture, clip.stabilization, sourceTime: sourceTime)
            if clip.effects.contains(where: \.enabled) {
                var context = EffectRenderer.Context(pixelScale: Compositor.pixelScale(picture.extent, in: size, clip.transform.fit,
                                                                                       original: layer.original),
                                                     sourceTime: sourceTime)
                context.finalQuality = instruction.finalQuality
                context.cacheKey = maskSource
                context.maskInputs = layer.maskInputs
                context.unchangedPhoto = layer.unchangedPhoto
                if case .track(let id, let orientation) = layer.source, let previous = layer.previous,
                   let quality = EffectRenderer.flowQuality(clip.effects, at: sourceTime) {
                    context.motion = self.motion.field(clip: clip, track: id, previous: previous, orientation: orientation,
                                                       request: request, at: time, outputFrame: outputFrame,
                                                       quality: quality, fitting: picture.extent, context: ciContext)
                }
                if case .track = layer.source, !masks.isEmpty, clip.movesTrackedRedaction {
                    // Protect the measured source before Mirror or another
                    // effect can move it. Keep the normal post-effect pass
                    // too: older projects may target the reflected copy.
                    picture = AnalysisRenderer.redact(picture, masks: masks.filter(\.hasTrackedRedaction),
                                                      pixelScale: context.pixelScale, sourceTime: sourceTime)
                }
                picture = EffectRenderer.apply(clip.effects, to: picture, context)
            }
            picture = Compositor.adjust(picture, clip.color, sourceTime: sourceTime, keepHighlights: pipeline.isHDR)
            // Masks are in the clip's own picture, so they are cut before it is placed and move with it.
            if masks.contains(where: { $0.mode != .cut }) {
                picture = AnalysisRenderer.redact(picture, masks: masks,
                                                  pixelScale: Compositor.pixelScale(picture.extent, in: size, clip.transform.fit,
                                                                                    original: layer.original),
                                                  sourceTime: sourceTime)
            }
            let cutting = Mask.cutting(masks)
            if !cutting.isEmpty {
                picture = MaskRenderer.apply(cutting, to: picture,
                                             pixelScale: Compositor.pixelScale(picture.extent, in: size, clip.transform.fit,
                                                                               original: layer.original),
                                             sourceTime: sourceTime)
            }
            picture = MotionBlur.place(picture, in: size, clip: clip, at: time, frame: outputFrame,
                                       shutter: EffectRenderer.shutterAngle(clip.effects, at: sourceTime),
                                       original: layer.original)
            if let moving {
                guard let moved = TransitionRenderer.apply(picture, kind: moving.0.kind, role: moving.0.role,
                                                           progress: moving.1, size: size, time: time) else { continue }
                picture = moved
            }
            if let dip, dip.1 > 0 {
                let color = dip.0
                let wash = CIImage(color: CIColor(red: color.red, green: color.green, blue: color.blue, alpha: CGFloat(dip.1)))
                    .cropped(to: picture.extent)
                // A masked clip dips only where it shows, so what its masks cut away stays cut away.
                picture = clip.masks.isEmpty ? wash.composited(over: picture)
                    : wash.applyingFilter("CISourceAtopCompositing", parameters: [kCIInputBackgroundImageKey: picture])
            }
            if let wipe { picture = picture.cropped(to: wipe) }
            if strength < 1 {
                picture = picture.applyingFilter("CIColorMatrix", parameters: [
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(strength)),
                ])
            }
            // Opacity, fades and dissolves are already in the picture's alpha, so they weaken the blend too.
            image = MaskRenderer.blend(picture, over: image, clip.blendMode)
        }
        return image
    }

    /// The source frame itself, when the frame is one plain video clip (`plainLayer`) whose frames are already the
    /// render size and the right way up: nothing to draw, the decoded frame is shown as it is.
    static func passthroughFrame(_ instruction: FrameInstruction, request: AVAsynchronousVideoCompositionRequest,
                                 at time: Time) -> CVPixelBuffer? {
        guard let layer = plainLayer(instruction, at: time), case .track(let id, let orientation) = layer.source,
              orientation == .up, layer.blend == nil, let buffer = request.sourceFrame(byTrackID: id) else { return nil }
        let extent = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        guard isIdentity(placement(extent, in: request.renderContext.size, layer.clip.transform(at: time),
                                   original: layer.original)) else { return nil }
        return buffer
    }

    /// The frame's only layer, when it is a video clip drawn as it is at this time: no effects, colour, masks,
    /// stabilisation, blend mode, transition, fade or opacity, and not moved, scaled or turned (keyframes
    /// included). Its fit mode may still size it (`passthroughFrame` checks that the frame needs no scaling).
    static func plainLayer(_ instruction: FrameInstruction, at time: Time) -> FrameLayer? {
        if instruction.plain != nil { return instruction.layers.first }
        guard instruction.layers.count == 1, let layer = instruction.layers.first,
              case .track = layer.source, layer.transition == nil else { return nil }
        let clip = layer.clip
        var color = clip.color
        if !color.keyframes.isEmpty { color = color.at(clip.sourceTime(at: time)) }
        // A saved hue selection or a bypassed section can differ from the
        // default grade without changing any pixels. Match the renderer.
        guard color.grade.active.isIdentity else { return nil }
        color.grade = .identity
        guard !clip.effects.contains(where: \.enabled), color.isIdentity, clip.masks.isEmpty, clip.stabilization == nil,
              clip.blendMode == .normal, layer.strength(at: time) >= 0.999 else { return nil }
        let t = clip.transform(at: time)
        guard t.x == 0, t.y == 0, t.scale == 1, t.rotation == 0 else { return nil }
        return layer
    }

    /// A relink can keep both UUIDs. Bind Vision masks to the file loaded for this lane,
    /// including its revision when the same path is reopened. No file probes while drawing.
    static func pictureKey(_ clip: Clip, url: URL, revision: MediaFileIdentity? = nil,
                           reverseLoad: UUID? = nil, pipeline: ColorPipeline) -> Int {
        var hasher = Hasher()
        hasher.combine(clip.id)
        hasher.combine(clip.mediaID)
        hasher.combine(url)
        hasher.combine(revision)
        hasher.combine(clip.reversed)
        hasher.combine(reverseLoad)
        hasher.combine(clip.slowMotionQuality)
        hasher.combine(clip.freeze)
        if clip.slowMotionQuality != .frameSampling {
            hasher.combine(clip.speed)
            hasher.combine(clip.speedRamp)
        }
        // Interpolation and pre-effect redaction can change the subject
        // detector's input. Hash the tracks once, while building the lane.
        let redactsSource = clip.movesTrackedRedaction
        if redactsSource || clip.slowMotionQuality != .frameSampling {
            hasher.combine(redactsSource)
            if redactsSource { hasher.combine(clip.transform.fit) }
            for mask in clip.masks where mask.hasTrackedRedaction { hasher.combine(mask) }
        }
        hasher.combine(clip.toneMapping)
        hasher.combine(pipeline)
        hasher.combine(clip.stabilization)
        return hasher.finalize()
    }

    /// Whether a placement leaves every pixel where it is (to well under a pixel).
    static func isIdentity(_ m: CGAffineTransform) -> Bool {
        abs(m.a - 1) < 1e-6 && abs(m.d - 1) < 1e-6 && abs(m.b) < 1e-6 && abs(m.c) < 1e-6
            && abs(m.tx) < 1e-3 && abs(m.ty) < 1e-3
    }

    func cancelAllPendingVideoCompositionRequests() {
        requests.cancel()
    }

    private func picture(for layer: FrameLayer, preview: Bool, request: AVAsynchronousVideoCompositionRequest, fitting size: CGSize,
                         at time: Time, context: CIContext) -> CIImage? {
        switch layer.source {
        case .track(let id, let orientation):
            guard let buffer = request.sourceFrame(byTrackID: id) else { return nil }
            // HLG and PQ frames (only in the pipelines that take them) are decoded to linear light, highlights
            // above white (HDRRenderer.swift).
            let hdr = pipeline.takesHDRSources ? HDRRenderer.transfer(of: buffer) : nil
            var image = HDRRenderer.sourceImage(buffer, transfer: hdr).oriented(orientation)
            if let blend = layer.blend {
                image = SlowMotion.picture(image, layer: layer, blend: blend, orientation: orientation, request: request,
                                           at: time, context: context)
            }
            // An SDR project with HDR clips the engine brings down itself: each by its clip's method.
            if hdr != nil, pipeline == .sdrToneMapped {
                image = HDRRenderer.toneMap(image, layer.clip.toneMapping ?? .automatic)
            }
            return image
        case .title(let content):
            // Its animation runs on the clip's own clock (see `TitleContent.layout`).
            return TitleRenderer.shared.image(content, size: size, preview: preview) {
                GameDialogue.frame(content, at: time - layer.clip.start, clipDuration: layer.clip.duration,
                                   wordClockOffset: layer.clip.sourceStart,
                                   frameDuration: Time(request.renderContext.videoComposition.frameDuration))
            }
        case .animated(let url, let animation, let ticket):
            let frame = animation.frameIndex(at: layer.clip.sourceTime(at: time))
            return AnimatedFrameCache.shared.image(url, frame: frame, maxSide: max(size.width, size.height) * 2,
                                                   ticket: ticket)
        case .graphic(let graphic, let title):
            let clip = layer.clip
            let clipTime = time - clip.start
            let progress = clip.duration > .zero ? Double(clipTime.flicks) / Double(clip.duration.flicks) : 0
            var picture = GraphicRenderer.shared.image(graphic, size: size, sourceTime: clip.sourceTime(at: time),
                                                       clipProgress: progress)
            if let title {
                let words = graphic.words(title, atClipTime: clipTime, clipDuration: clip.duration)
                let drawn = TitleRenderer.shared.image(words, size: size, preview: preview && graphic.counter == nil) {
                    GameDialogue.frame(words, at: clipTime, clipDuration: clip.duration, wordClockOffset: clip.sourceStart,
                                       frameDuration: Time(request.renderContext.videoComposition.frameDuration))
                }
                if let drawn {
                    picture = drawn.composited(over: picture).cropped(to: CGRect(origin: .zero, size: size))
                }
            }
            return picture
        case .still, .adjustment, .nested:
            return nil   // handled directly by `draw`
        }
    }

    /// A clip's colour: the basic correction, then its look and grade (`ColorGradeRenderer`, keyframes read at
    /// `sourceTime`). Nothing is done for the identity. `keepHighlights` (HDR projects): the look and grade, made for
    /// SDR, work on the picture up to reference white and leave what is above it as it is.
    static func adjust(_ picture: CIImage, _ color: ColorAdjustment, sourceTime: Time = .zero,
                       keepHighlights: Bool = false) -> CIImage {
        let c = color.at(sourceTime)
        var out = picture
        if c.exposure != 0 {
            out = out.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: c.exposure])
        }
        if c.contrast != 1 || c.saturation != 1 {
            out = out.applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: c.saturation, kCIInputContrastKey: c.contrast, kCIInputBrightnessKey: 0,
            ])
        }
        if c.temperature != 0 || c.tint != 0 {
            // The picture is taken as lit by a bluer light (warmer result) or a warmer one (cooler result).
            out = out.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: 6500 + 3000 * CGFloat(c.temperature), y: 100 * CGFloat(c.tint)),
                "inputTargetNeutral": CIVector(x: 6500, y: 0),
            ])
        }
        let corrected = out.cropped(to: picture.extent)
        return ColorGradeRenderer.apply(corrected, c, sourceTime: sourceTime, keepHighlights: keepHighlights)
    }

    /// Sizes a picture to the frame by the clip's fit mode, then applies the clip's own scale, turn and position.
    /// `original`: see `FrameLayer.original`.
    static func place(_ picture: CIImage, in size: CGSize, _ t: ClipTransform, original: CGFloat = 0) -> CIImage {
        let extent = picture.extent
        guard extent.width > 0, extent.height > 0 else { return picture }
        let base = baseScale(extent, in: size, t.fit, original: original)
        let smallest = min(base.width, base.height) * CGFloat(t.scale)
        return picture.transformed(by: placement(extent, in: size, t, original: original), highQualityDownsample: smallest < 0.5)
    }

    /// How much a picture with this extent is scaled across and up to be sized to the frame by a fit mode (the
    /// clip's own scale aside).
    static func baseScale(_ extent: CGRect, in size: CGSize, _ fit: FitMode, original: CGFloat) -> CGSize {
        guard extent.width > 0, extent.height > 0 else { return CGSize(width: 1, height: 1) }
        let across = size.width / extent.width, up = size.height / extent.height
        let inside = min(across, up)
        switch fit {
        case .fit: return CGSize(width: inside, height: inside)
        case .fill: return CGSize(width: max(across, up), height: max(across, up))
        case .stretch: return CGSize(width: across, height: up)
        case .original:
            guard original > 0, original.isFinite else { return CGSize(width: inside, height: inside) }
            let s = size.width * original / extent.width
            return CGSize(width: s, height: s)
        }
    }

    /// Where `place` puts a picture with this extent.
    static func placement(_ extent: CGRect, in size: CGSize, _ t: ClipTransform, original: CGFloat = 0) -> CGAffineTransform {
        let base = baseScale(extent, in: size, t.fit, original: original)
        var m = CGAffineTransform(translationX: -extent.midX, y: -extent.midY)
        // Stretched before it is turned: a stretched picture turns as the frame-shaped picture it now is.
        m = m.concatenating(CGAffineTransform(scaleX: base.width * CGFloat(t.scale), y: base.height * CGFloat(t.scale)))
        // Core Image's y axis points up; the editor's turns are clockwise and its y points down.
        m = m.concatenating(CGAffineTransform(rotationAngle: -CGFloat(t.rotation) * .pi / 180))
        m = m.concatenating(CGAffineTransform(translationX: size.width * (0.5 + CGFloat(t.x)), y: size.height * (0.5 - CGFloat(t.y))))
        return m
    }

    /// The picture's pixels per pixel of a 1080-high frame, where its fit mode puts it in the frame (the clip's
    /// own scale aside, so a blur grows with the clip when it is zoomed in, as if it were part of the picture).
    static func pixelScale(_ extent: CGRect, in size: CGSize, _ fit: FitMode = .fit, original: CGFloat = 0) -> CGFloat {
        guard extent.width > 0, extent.height > 0, size.height > 0 else { return 1 }
        let up = baseScale(extent, in: size, fit, original: original).height
        return up > 0 ? size.height / 1080 / up : 1
    }

    /// Which way up a video track's frames are, from its preferred transform (iPhone videos are stored sideways).
    static func orientation(_ t: CGAffineTransform) -> CGImagePropertyOrientation {
        switch (t.a.rounded(), t.b.rounded(), t.c.rounded(), t.d.rounded()) {
        case (0, 1, -1, 0): return .right
        case (0, -1, 1, 0): return .left
        case (-1, 0, 0, -1): return .down
        case (-1, 0, 0, 1): return .upMirrored
        case (1, 0, 0, -1): return .downMirrored
        // A quarter turn and mirrored (the front camera in portrait with mirroring on).
        case (0, 1, 1, 0): return .leftMirrored
        case (0, -1, -1, 0): return .rightMirrored
        default: return .up
        }
    }
}

// These final pipeline variants add no mutable state to the synchronised base class.
/// An SDR project with HDR clips that use the engine's own tone mapping (`ColorPipeline.sdrToneMapped`).
final class ToneMappingCompositor: Compositor, @unchecked Sendable {
    override class var pipeline: ColorPipeline { .sdrToneMapped }
}

/// An HDR project, or export, in HLG.
final class HLGCompositor: Compositor, @unchecked Sendable {
    override class var pipeline: ColorPipeline { .hdr(.hlg) }
}

/// An HDR project, or export, in PQ.
final class PQCompositor: Compositor, @unchecked Sendable {
    override class var pipeline: ColorPipeline { .hdr(.pq) }
}

extension UIColor {
    convenience init(_ c: RGBA) {
        self.init(red: CGFloat(c.red), green: CGFloat(c.green), blue: CGFloat(c.blue), alpha: CGFloat(c.alpha))
    }
}
