import AVFoundation
import CoreGraphics
import CoreImage
import CoreVideo
import EditorCore
import Foundation

/// The scopes of the frame on screen, ready to draw: small pictures (light traces on a clear background, to lay
/// over the panel's own background and scale lines) and the numbers they were made from.
struct ScopeImages {
    /// Luma per column of the frame: x across the frame, up is brighter (top 100 %).
    var waveform: CGImage?
    /// Red, green and blue waveforms side by side, each a third of the width.
    var parade: CGImage?
    /// Square: right is blue, up is red (Cb, Cr); the centre is grey. Draw the colour targets with
    /// `ScopeAnalysis.vectorTarget(_:side:)` with `vectorscopeSide`.
    var vectorscope: CGImage?
    var vectorscopeSide: Int
    /// Red, green and blue histograms overlaid (256 across, brighter where channels overlap); the counts are in
    /// `analysis.histogram`.
    var histogram: CGImage?
    var analysis: ScopeAnalysis
    /// The kinds this was made for.
    var kinds: Set<ScopeKind>
    /// When the frame was analysed (system uptime).
    var made: TimeInterval
    var toneMapped = false
}

/// Takes frames the compositor has drawn, at most `interval` apart, shrinks each on the graphics chip and turns it
/// into scopes on a background queue. Frames that come while one is being analysed are skipped, so playback never
/// waits for it.
final class ScopeTap: @unchecked Sendable {
    /// The frame is shrunk to this width first (its height follows): enough for scopes, quick to analyse.
    static let width = 256
    static let vectorSide = 128
    static let levels = 128

    private let interval: TimeInterval = 0.1
    /// Called on the main thread with each new set.
    var onScopes: ((ScopeImages) -> Void)?

    private let lock = NSLock()
    private var wanted: Set<ScopeKind> = []
    private var busy = false
    private var generation = 0
    private var last: TimeInterval = 0
    private let queue = DispatchQueue(label: "editor.scopes", qos: .utility)

    var kinds: Set<ScopeKind> {
        get { lock.withLock { wanted } }
        set { lock.withLock { wanted = newValue; generation &+= 1; last = 0 } }
    }

    /// Keep the 10 Hz limit through composition changes during drags.
    func invalidate() { lock.withLock { generation &+= 1 } }

    /// From the compositor, once a frame is drawn. Returns at once.
    func offer(_ buffer: CVPixelBuffer, context: CIContext) {
        let now = ProcessInfo.processInfo.systemUptime
        let work: (Set<ScopeKind>, Int)? = lock.withLock {
            guard !wanted.isEmpty, !busy, now - last >= interval else { return nil }
            busy = true
            last = now
            return (wanted, generation)
        }
        guard let (kinds, token) = work else { return }
        queue.async {
            let scopes = ScopeTap.measure(buffer, context: context, kinds: kinds)
            self.lock.withLock { self.busy = false }
            guard let scopes else { return }
            DispatchQueue.main.async {
                guard self.lock.withLock({ self.generation == token }) else { return }
                self.onScopes?(scopes)
            }
        }
    }

    /// Core's luma and vectorscope use Rec. 709 coefficients. The compositor
    /// writes encoded HLG/PQ in BT.2020, so decode and map those highlights to
    /// Rec. 709 first. This is an SDR reference view, not a nit meter.
    static func measure(_ buffer: CVPixelBuffer, context: CIContext, kinds: Set<ScopeKind>,
                        transfer: TransferFunction? = nil) -> ScopeImages? {
        let signal = transfer ?? HDRRenderer.transfer(of: buffer) ?? .sdr
        if signal == .sdr {
            return shrink(buffer, context: context).map { scopes(of: $0, kinds: kinds) }
        }
        let linear = HDRRenderer.sourceImage(buffer, transfer: signal)
        let mapped = HDRRenderer.toneMap(linear, .automatic)
        guard let pixels = shrink(mapped, context: Compositor.hdrPreviewContext, colorSpace: ColorGradeRenderer.gradeSpace)
        else { return nil }
        var result = scopes(of: pixels, kinds: kinds)
        result.toneMapped = true
        return result
    }

    /// The frame shrunk to `width` across as 8-bit RGBA, its values as drawn (no colour conversion).
    static func shrink(_ buffer: CVPixelBuffer, context: CIContext) -> FramePixels? {
        // NSNull: the values are taken as they are, so the scopes show what was written to the frame.
        let image = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
        return shrink(image, context: context, colorSpace: nil)
    }

    /// A picture shrunk to `width` across as 8-bit RGBA, in `colorSpace` (nil: its values as they are).
    static func shrink(_ image: CIImage, context: CIContext, colorSpace: CGColorSpace?, width: Int = ScopeTap.width) -> FramePixels? {
        let extent = image.extent
        guard extent.width >= 1, extent.height >= 1, !extent.isInfinite else { return nil }
        let w = min(width, Int(extent.width))
        let scale = CGFloat(w) / extent.width
        let h = max(1, Int((extent.height * scale).rounded()))
        let small = image.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY)
            .concatenating(CGAffineTransform(scaleX: scale, y: scale)), highQualityDownsample: true)
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        bytes.withUnsafeMutableBytes { raw in
            context.render(small, toBitmap: raw.baseAddress!, rowBytes: w * 4,
                           bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBA8, colorSpace: colorSpace)
        }
        return FramePixels(width: w, height: h, layout: .rgba, bytes: bytes)
    }

    static func scopes(of pixels: FramePixels, kinds: Set<ScopeKind>) -> ScopeImages {
        let analysis = ScopeAnalysis.analyse(pixels, kinds: kinds, levels: levels, vectorSize: vectorSide)
        var out = ScopeImages(vectorscopeSide: vectorSide, analysis: analysis, kinds: kinds,
                              made: ProcessInfo.processInfo.systemUptime)
        if let wave = analysis.waveform { out.waveform = picture([(wave, (0.85, 1, 0.85))]) }
        if let parade = analysis.parade, parade.count == 3 {
            out.parade = picture([(parade[0], (1, 0.25, 0.25)), (parade[1], (0.25, 1, 0.25)), (parade[2], (0.3, 0.45, 1))],
                                 sideBySide: true)
        }
        if let vector = analysis.vectorscope { out.vectorscope = picture([(vector, (0.9, 1, 0.9))]) }
        if let histogram = analysis.histogram { out.histogram = histogramPicture(histogram) }
        return out
    }

    /// Grids as light on clear: overlaid, or side by side.
    private static func picture(_ grids: [(ScopeGrid, (Double, Double, Double))], sideBySide: Bool = false) -> CGImage? {
        guard let first = grids.first?.0, first.width > 0, first.height > 0 else { return nil }
        let w = sideBySide ? first.width * grids.count : first.width, h = first.height
        var rgba = [Float](repeating: 0, count: w * h * 4)
        for (n, (grid, tint)) in grids.enumerated() {
            let values = grid.intensities()
            let left = sideBySide ? n * grid.width : 0
            for y in 0..<grid.height {
                for x in 0..<grid.width {
                    let v = values[y * grid.width + x]
                    guard v > 0 else { continue }
                    let i = (y * w + left + x) * 4
                    rgba[i] += v * Float(tint.0); rgba[i + 1] += v * Float(tint.1); rgba[i + 2] += v * Float(tint.2)
                    rgba[i + 3] = max(rgba[i + 3], v)
                }
            }
        }
        return image(rgba, width: w, height: h)
    }

    /// 256 × 100: each channel's share filled from the bottom, the tallest bin reaching the top.
    private static func histogramPicture(_ h: ScopeHistogram) -> CGImage? {
        let w = 256, height = 100
        let top = Double(max(h.red.max() ?? 0, h.green.max() ?? 0, h.blue.max() ?? 0, 1))
        var rgba = [Float](repeating: 0, count: w * height * 4)
        for (channel, bins) in [h.red, h.green, h.blue].enumerated() {
            for x in 0..<w {
                // Square root, so small bins still show beside a tall one.
                let filled = Int((Double(bins[x]) / top).squareRoot() * Double(height))
                for row in max(0, height - filled)..<height {
                    let i = (row * w + x) * 4
                    rgba[i + channel] = 0.8
                    rgba[i + 3] = 0.8
                }
            }
        }
        return image(rgba, width: w, height: height)
    }

    /// Premultiplied 8-bit RGBA from 0…1 floats (colour clamped to alpha).
    private static func image(_ rgba: [Float], width: Int, height: Int) -> CGImage? {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let a = min(rgba[i + 3], 1)
            bytes[i] = UInt8(min(rgba[i], a) * 255); bytes[i + 1] = UInt8(min(rgba[i + 1], a) * 255)
            bytes[i + 2] = UInt8(min(rgba[i + 2], a) * 255); bytes[i + 3] = UInt8(a * 255)
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// Main-thread owner. During playback and slider drags, measure frames the
/// compositor already draws. A paused seek, including the last seek of a
/// scrub, gets one exact read once the position has stopped changing.
final class ScopeMonitor {
    private let tap = ScopeTap()
    private weak var attached: Compositor?
    private var timer: Timer?
    private var paused = ScopeSettling<Time>()
    private let queue = DispatchQueue(label: "editor.scope-still", qos: .utility)

    func show(_ kinds: Set<ScopeKind>, player: PlayerEngine, dragging: @escaping () -> Bool,
              receive: @escaping (ScopeImages?) -> Void) {
        timer?.invalidate()
        timer = nil
        attached?.scopeTap = nil
        attached = nil
        player.scopeDrawingChanged = nil
        paused.invalidate()
        tap.kinds = kinds
        tap.onScopes = nil
        guard !kinds.isEmpty else { return }

        let position = { [weak player] () -> Time? in
            guard let player, !player.isPlaying, !dragging(), player.player.currentItem != nil else { return nil }
            return min(player.time, PlayerEngine.lastFrameStart(duration: player.duration, frame: player.frame))
        }
        tap.onScopes = { [weak self] images in
            guard let self, images.kinds == kinds else { return }
            // A queued compositor frame can arrive after the exact paused sample.
            if !self.paused.settled || position() == nil { receive(images) }
        }
        player.scopeDrawingChanged = { [weak self, weak player] in
            guard let self, let player else { return }
            self.paused.invalidate()
            self.tap.invalidate()
            self.attach(player)
            if player.player.currentItem == nil { receive(nil) }
        }
        let check = { [weak self, weak player] in
            guard let self, let player else { return }
            self.attach(player)
            // During playback the tap already has the output frames. Avoid
            // fetching AVFoundation's paused-frame composition on each tick.
            guard let time = position(), let item = player.player.currentItem,
                  let composition = item.videoComposition else {
                _ = self.paused.observe(nil)
                return
            }
            guard let token = self.paused.observe(time) else { return }
            let request = PausedScopeFrame(asset: item.asset, composition: composition, time: time, kinds: kinds)
            self.queue.async { [weak self] in
                let images = autoreleasepool { request.measure() }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.paused.finish(token, current: position()) else { return }
                    receive(images)
                }
            }
        }
        check()
        let timer = Timer(timeInterval: 0.1, repeats: true) { _ in check() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func attach(_ player: PlayerEngine) {
        let current = player.player.currentItem?.customVideoCompositor as? Compositor
        guard current !== attached else { return }
        attached?.scopeTap = nil
        current?.scopeTap = tap
        attached = current
    }

    deinit { timer?.invalidate() }
}

/// The player installs immutable composition snapshots. A single worker reads
/// the original output pixel format to avoid AVAssetImageGenerator silently
/// converting HDR to SDR before the scopes see the signal.
struct PausedScopeFrame: @unchecked Sendable {
    let asset: AVAsset
    let composition: AVVideoComposition
    let time: Time
    let kinds: Set<ScopeKind>

    func measure() -> ScopeImages? {
        let tracks = asset.tracks(withMediaType: .video)
        guard !tracks.isEmpty, let reader = try? AVAssetReader(asset: asset) else { return nil }
        let transfer = MediaColorInfo.detect(transferFunction: composition.colorTransferFunction, primaries: nil).transfer
        let format = transfer == .sdr ? kCVPixelFormatType_32BGRA : HDRRenderer.renderFormat
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: format,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        output.videoComposition = composition
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        reader.timeRange = CMTimeRange(start: time.cm, duration: composition.frameDuration)
        guard reader.startReading() else { return nil }
        defer { reader.cancelReading() }
        guard let sample = output.copyNextSampleBuffer(), let buffer = CMSampleBufferGetImageBuffer(sample) else { return nil }
        return ScopeTap.measure(buffer, context: Compositor.previewContext, kinds: kinds, transfer: transfer)
    }
}
