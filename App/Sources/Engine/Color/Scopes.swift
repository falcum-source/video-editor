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
}

/// Takes frames the compositor has drawn, at most `interval` apart, shrinks each on the graphics chip and turns it
/// into scopes on a background queue. Frames that come while one is being analysed are skipped, so playback never
/// waits for it.
final class ScopeTap: @unchecked Sendable {
    /// The frame is shrunk to this width first (its height follows): enough for scopes, quick to analyse.
    static let width = 256
    static let vectorSide = 128
    static let levels = 128

    var interval: TimeInterval = 0.1
    /// Called on the main thread with each new set.
    var onScopes: ((ScopeImages) -> Void)?

    private let lock = NSLock()
    private var wanted: Set<ScopeKind> = []
    private var busy = false
    private var last: TimeInterval = 0
    private let queue = DispatchQueue(label: "editor.scopes", qos: .utility)

    var kinds: Set<ScopeKind> {
        get { lock.withLock { wanted } }
        set { lock.withLock { wanted = newValue } }
    }

    /// The next frame offered is analysed whatever the time since the last one (after a seek while paused).
    func wantNextFrame() { lock.withLock { last = 0 } }

    /// From the compositor, once a frame is drawn. Returns at once.
    func offer(_ buffer: CVPixelBuffer, context: CIContext) {
        let now = ProcessInfo.processInfo.systemUptime
        let kinds: Set<ScopeKind>? = lock.withLock {
            guard !wanted.isEmpty, !busy, now - last >= interval else { return nil }
            busy = true
            last = now
            return wanted
        }
        guard let kinds else { return }
        queue.async {
            let pixels = ScopeTap.shrink(buffer, context: context)
            let scopes = pixels.map { ScopeTap.scopes(of: $0, kinds: kinds) }
            self.lock.withLock { self.busy = false }
            guard let scopes else { return }
            DispatchQueue.main.async { self.onScopes?(scopes) }
        }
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

/// Keeps a scope tap on the player's compositor while scopes are shown (a new timeline or preview size brings a
/// new compositor). Main thread.
final class ScopeMonitor {
    let tap = ScopeTap()
    private(set) var kinds: Set<ScopeKind> = []
    private weak var attached: Compositor?
    private var timer: Timer?

    /// Starts (non-empty) or stops watching. `compositor` gives the player's compositor now; `redraw` draws the
    /// frame on screen again when paused, so a new compositor or panel gets scopes at once.
    func show(_ kinds: Set<ScopeKind>, compositor: @escaping () -> Compositor?, redraw: @escaping () -> Void) {
        self.kinds = kinds
        tap.kinds = kinds
        timer?.invalidate()
        timer = nil
        guard !kinds.isEmpty else {
            attached?.scopeTap = nil
            attached = nil
            return
        }
        let check = { [weak self] in
            guard let self else { return }
            let now = compositor()
            guard now !== self.attached else { return }
            self.attached?.scopeTap = nil
            now?.scopeTap = self.tap
            self.attached = now
            self.tap.wantNextFrame()
            redraw()
        }
        attached = nil
        check()
        let timer = Timer(timeInterval: 0.25, repeats: true) { _ in check() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    deinit { timer?.invalidate() }
}
