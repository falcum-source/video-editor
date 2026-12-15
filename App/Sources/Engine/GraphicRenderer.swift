import CoreImage
import EditorCore
import UIKit

/// Draws a graphic's shapes (Core: Graphics.swift) with Core Graphics as a picture the size of the frame. Where
/// each shape is at a moment is worked out in the core (`GraphicShape.state`); a graphic that isn't moving is drawn
/// once and kept, like a title (`TitleRenderer`). Only the part of the frame the shapes cover is drawn.
final class GraphicRenderer {
    static let shared = GraphicRenderer()

    private final class Picture {
        let image: CIImage
        init(_ image: CIImage) { self.image = image }
    }

    /// What a drawing depends on: the shapes' looks and where they are at that moment, and the frame's size.
    private final class Key: NSObject {
        let looks: [GraphicShape]
        let states: [ShapeState]
        let width: Int, height: Int
        init(looks: [GraphicShape], states: [ShapeState], width: Int, height: Int) {
            self.looks = looks; self.states = states; self.width = width; self.height = height
        }
        override var hash: Int {
            var h = Hasher()
            h.combine(looks); h.combine(states); h.combine(width); h.combine(height)
            return h.finalize()
        }
        override func isEqual(_ object: Any?) -> Bool {
            guard let o = object as? Key else { return false }
            return width == o.width && height == o.height && states == o.states && looks == o.looks
        }
    }

    // Safe from several threads (the preview's and the export's compositors).
    private let pictures = NSCache<Key, Picture>()

    init() { pictures.totalCostLimit = CacheBudget.device.graphics }

    /// Forgets every drawn graphic (a memory warning).
    func clear() { pictures.removeAllObjects() }

    /// The shapes as drawn at one moment (`sourceTime`: the clip's media time, for keyframes; `clipProgress`: how
    /// far through its clip, for a progress bar), exactly the frame's size.
    func image(_ graphic: GraphicContent, size: CGSize, sourceTime: Time, clipProgress: Double) -> CIImage {
        let frame = CGRect(origin: .zero, size: size)
        let clear = CIImage(color: .clear).cropped(to: frame)
        guard size.width >= 1, size.height >= 1, !graphic.shapes.isEmpty else { return clear }
        let states = graphic.shapes.map {
            $0.state(at: sourceTime, clipProgress: clipProgress, frameWidth: Double(size.width), frameHeight: Double(size.height))
        }
        // The looks without the numbers (those are in the states), so keyframes alone don't make new keys.
        let looks = graphic.shapes.map { shape -> GraphicShape in
            var look = shape
            look.parameters = [:]
            look.id = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
            return look
        }
        let key = Key(looks: looks, states: states, width: Int(size.width), height: Int(size.height))
        if let kept = pictures.object(forKey: key) { return kept.image }

        var region = CGRect.null
        for (shape, state) in zip(graphic.shapes, states) where state.opacity > 0.001 && state.reveal > 0.0001 {
            region = region.union(GraphicRenderer.bounds(shape, state, frameHeight: size.height))
        }
        region = region.intersection(frame).integral
        guard !region.isNull, region.width >= 1, region.height >= 1 else { return clear }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let drawn = UIGraphicsImageRenderer(size: region.size, format: format).image { context in
            let cg = context.cgContext
            cg.translateBy(x: -region.minX, y: -region.minY)
            for (shape, state) in zip(graphic.shapes, states) where state.opacity > 0.001 && state.reveal > 0.0001 {
                GraphicRenderer.draw(shape, state, in: cg, frameHeight: size.height)
            }
        }
        guard let cg = drawn.cgImage else { return clear }
        let picture = CIImage(cgImage: cg)
            .transformed(by: CGAffineTransform(translationX: region.minX, y: size.height - region.maxY))
            .composited(over: clear).cropped(to: frame)
        pictures.setObject(Picture(picture), forKey: key, cost: cg.bytesPerRow * cg.height)
        return picture
    }

    // MARK: Drawing

    /// Where a shape can paint, its stroke and shadow included (editor coordinates, y down).
    private static func bounds(_ shape: GraphicShape, _ s: ShapeState, frameHeight: CGFloat) -> CGRect {
        let half = hypot(s.width, max(s.height, 0)) / 2
        var margin = s.strokeWidth
        if let shadow = shape.shadow {
            margin += (shadow.radius * 3 + max(abs(shadow.offsetX), abs(shadow.offsetY))) * Double(frameHeight)
        }
        let r = CGFloat(half + margin + 2)
        return CGRect(x: s.centerX - Double(r), y: s.centerY - Double(r), width: Double(2 * r), height: Double(2 * r))
    }

    private static func cgColor(_ c: RGBA) -> CGColor { UIColor(c).cgColor }

    private static func path(_ shape: GraphicShape, _ s: ShapeState) -> CGPath {
        let w = CGFloat(s.width), h = CGFloat(s.height)
        let box = CGRect(x: -w / 2, y: -h / 2, width: w, height: h)
        switch shape.kind {
        case .rectangle:
            return CGPath(rect: box, transform: nil)
        case .roundedRectangle:
            let r = min(CGFloat(s.cornerRadius), min(w, h) / 2)
            return r > 0 ? CGPath(roundedRect: box, cornerWidth: r, cornerHeight: r, transform: nil) : CGPath(rect: box, transform: nil)
        case .ellipse:
            return CGPath(ellipseIn: box, transform: nil)
        case .line, .arrow, .polygon, .star:
            let points = shape.outline(width: s.width, height: s.height).map { CGPoint(x: $0.x, y: $0.y) }
            let p = CGMutablePath()
            guard let first = points.first else { return p }
            if shape.kind == .arrow, points.count == 5 {
                p.move(to: points[0]); p.addLine(to: points[1])
                p.move(to: points[2]); p.addLine(to: points[3]); p.addLine(to: points[4])
            } else {
                p.move(to: first)
                for point in points.dropFirst() { p.addLine(to: point) }
                if !shape.kind.isOpen { p.closeSubpath() }
            }
            return p
        }
    }

    private static func draw(_ shape: GraphicShape, _ s: ShapeState, in cg: CGContext, frameHeight: CGFloat) {
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.translateBy(x: s.centerX, y: s.centerY)
        cg.rotate(by: CGFloat(s.rotation * .pi / 180))
        cg.setAlpha(CGFloat(s.opacity))
        let w = CGFloat(s.width), h = CGFloat(s.height), stroke = CGFloat(s.strokeWidth)
        if s.reveal < 1 {
            // Shown from its left edge so far (a progress bar); the stroke and shadow around it too.
            let pad = stroke + frameHeight
            cg.clip(to: CGRect(x: -w / 2 - pad, y: -h / 2 - pad, width: pad + w * CGFloat(s.reveal), height: h + 2 * pad))
        }
        // One layer, so the shadow falls from the whole shape (fill and stroke) at once.
        if let shadow = shape.shadow, shadow.color.alpha > 0 {
            cg.setShadow(offset: CGSize(width: shadow.offsetX * Double(frameHeight), height: shadow.offsetY * Double(frameHeight)),
                         blur: CGFloat(shadow.radius) * frameHeight, color: cgColor(shadow.color))
        }
        cg.beginTransparencyLayer(auxiliaryInfo: nil)
        let outline = GraphicRenderer.path(shape, s)
        if !shape.kind.isOpen {
            if let gradient = shape.gradient, gradient.colors.count >= 2,
               let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: gradient.colors.map(cgColor) as CFArray,
                                  locations: nil) {
                cg.saveGState()
                cg.addPath(outline)
                cg.clip()
                if gradient.radial {
                    cg.drawRadialGradient(g, startCenter: .zero, startRadius: 0, endCenter: .zero,
                                          endRadius: max(w, h) / 2, options: [.drawsAfterEndLocation])
                } else {
                    let a = CGFloat(gradient.angle * .pi / 180)
                    let reach = (abs(cos(a)) * w + abs(sin(a)) * h) / 2
                    let d = CGPoint(x: cos(a) * reach, y: sin(a) * reach)
                    cg.drawLinearGradient(g, start: CGPoint(x: -d.x, y: -d.y), end: d,
                                          options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                }
                cg.restoreGState()
            } else if let fill = shape.fill, fill.alpha > 0 {
                cg.addPath(outline)
                cg.setFillColor(cgColor(fill))
                cg.fillPath()
            }
        }
        if let color = shape.stroke, color.alpha > 0, stroke > 0 {
            cg.addPath(outline)
            cg.setStrokeColor(cgColor(color))
            cg.setLineWidth(stroke)
            cg.setLineJoin(.round)
            cg.setLineCap(shape.kind.isOpen ? .round : .butt)
            cg.strokePath()
        }
        cg.endTransparencyLayer()
    }
}
