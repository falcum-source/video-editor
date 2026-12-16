import CoreImage
import EditorCore
import Foundation

struct TemplatePreviewRequest: Hashable, Sendable {
    let template: GraphicTemplate
    let options: TemplateOptions
    let aspect: Double
    let duration: Time
    let time: Time
    let cropped: Bool

    init(template: GraphicTemplate, options: TemplateOptions, settings: ProjectSettings,
         duration: Time?, cropped: Bool, progress: Double) {
        self.template = template
        self.options = options
        self.cropped = cropped
        aspect = Double(max(settings.width, 1)) / Double(max(settings.height, 1))
        let rate = settings.frameRate
        let length = max(rate.frame, rate.floor(duration ?? template.referenceDuration))
        self.duration = length
        let fraction = cropped || !progress.isFinite ? 0.5 : min(max(progress, 0), 1)
        time = min(rate.floor(length.scaled(by: fraction)), length - rate.frame)
    }

    var size: CGSize {
        let side: CGFloat = cropped ? 640 : 768
        return CGSize(width: max(1, (side * min(1, CGFloat(aspect))).rounded()),
                      height: max(1, (side / max(1, CGFloat(aspect))).rounded()))
    }
}

/// Serialise gallery work and skip requests that scrolled out of view while queued.
/// The editor stays on the main actor. Only value snapshots and finished CGImages cross over.
actor TemplatePreviewRenderer {
    static let gallery = TemplatePreviewRenderer()

    private final class Key: NSObject {
        let request: TemplatePreviewRequest
        init(_ request: TemplatePreviewRequest) { self.request = request }
        override var hash: Int { request.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? Key)?.request == request }
    }

    private let stills = NSCache<Key, CGImage>()
    private var settings: (request: TemplatePreviewRequest, parts: [TemplatePart])?

    init() {
        stills.totalCostLimit = 12 * 1024 * 1024
        stills.countLimit = 48
    }

    func image(for request: TemplatePreviewRequest) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let key = request.cropped ? Key(request) : nil
        if let key, let cached = stills.object(forKey: key) { return cached }
        let parts: [TemplatePart]
        if !request.cropped, let last = settings,
           last.request.template == request.template, last.request.options == request.options,
           last.request.aspect == request.aspect, last.request.duration == request.duration {
            parts = last.parts
        } else {
            parts = request.template.parts(request.options, aspect: request.aspect, duration: request.duration)
            if !request.cropped { settings = (request, parts) }
        }
        let frame = CGRect(origin: .zero, size: request.size)
        let picture = Self.picture(parts: parts, size: frame.size, time: request.time, duration: request.duration)
        guard !Task.isCancelled,
              let image = ColorFrames.context.createCGImage(picture, from: frame) else { return nil }
        guard let key else { return image }
        let result = Self.trim(image)
        // A cropped CGImage can retain its original provider.
        stills.setObject(result, forKey: key, cost: image.height * image.bytesPerRow)
        return result
    }

    static func picture(parts: [TemplatePart], size: CGSize, time: Time, duration: Time) -> CIImage {
        let frame = CGRect(origin: .zero, size: size)
        let clear = CIImage(color: .clear).cropped(to: frame)
        var result = clear
        let progress = duration > .zero ? Double(time.flicks) / Double(duration.flicks) : 0
        for part in parts {
            var layer = clear
            var title = part.title
            if let graphic = part.graphic {
                layer = GraphicRenderer.shared.image(graphic, size: size, sourceTime: time, clipProgress: progress)
                title = graphic.words(title, atClipTime: time, clipDuration: duration)
            }
            if !title.text.isEmpty {
                let state = GameDialogue.frame(title, at: time, clipDuration: duration)
                if let text = TitleRenderer.shared.image(title, size: size, state: state) {
                    layer = text.composited(over: layer).cropped(to: frame)
                }
            }
            let placed = Compositor.place(layer, in: size, part.transform)
            result = placed.composited(over: result).cropped(to: frame)
        }
        return result
    }

    /// Only gallery stills need a crop. Measure actual ink including counters, strokes and shadows.
    static func trim(_ image: CGImage) -> CGImage {
        let w = image.width, h = image.height
        let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let mask = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: format),
              let bytes = mask.data?.assumingMemoryBound(to: UInt8.self) else { return image }
        mask.setBlendMode(.copy)
        mask.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var left = w, right = -1, top = h, bottom = -1
        let stride = mask.bytesPerRow
        withExtendedLifetime(mask) {
            for y in 0..<h {
                let row = bytes.advanced(by: y * stride)
                var start = 0, end = w - 1
                while start < w && row[start * 4 + 3] == 0 { start += 1 }
                guard start < w else { continue }
                while end > start && row[end * 4 + 3] == 0 { end -= 1 }
                left = min(left, start)
                right = max(right, end)
                top = min(top, y)
                bottom = y
            }
        }
        guard left <= right else { return image }
        return image.cropping(to: CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)) ?? image
    }
}
