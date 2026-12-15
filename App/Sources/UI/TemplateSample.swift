import EditorCore
import SwiftUI

/// The gallery fits the artwork itself. Settings show its position in the full project frame.
struct TemplateSample: View {
    let model: EditorModel
    let template: GraphicTemplate
    let options: TemplateOptions
    var duration: EditorCore.Time?
    var cropped = true

    var body: some View {
        let settings = model.project.settings
        let ratio = CGFloat(settings.width) / CGFloat(max(1, settings.height))
        let length = duration ?? template.referenceDuration
        let parts = model.templatePreview(template, options: options, duration: length)
        let fitArtwork = cropped
        Canvas { context, size in
            let frame = CGRect(x: 0, y: 0, width: 600 * ratio, height: 600)
            let sampleTime = length.scaled(by: 0.5)
            let artwork = Self.bounds(parts, frame: frame, time: sampleTime)
            let box = fitArtwork && !artwork.isEmpty ? artwork : frame
            let scale = min(size.width / box.width, size.height / box.height) * (fitArtwork ? 0.84 : 1)
            context.translateBy(x: size.width / 2, y: size.height / 2)
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -box.midX, y: -box.midY)

            for part in parts {
                let x = frame.width * CGFloat(part.transform.x)
                let y = frame.height * CGFloat(part.transform.y)
                for shape in part.graphic?.shapes ?? [] {
                    let state = shape.state(at: sampleTime, clipProgress: 0.5,
                                            frameWidth: Double(frame.width), frameHeight: Double(frame.height))
                    let path = Self.outline(shape, state: state)
                    var layer = context
                    layer.translateBy(x: x + CGFloat(state.centerX), y: y + CGFloat(state.centerY))
                    layer.rotate(by: .degrees(state.rotation))
                    layer.opacity = state.opacity
                    if let gradient = shape.gradient, !gradient.colors.isEmpty {
                        let colors = Gradient(colors: gradient.colors.map(\.captionColor))
                        let box = path.boundingRect
                        layer.fill(path, with: .linearGradient(colors, startPoint: CGPoint(x: box.minX, y: box.minY),
                                                               endPoint: CGPoint(x: box.maxX, y: box.maxY)))
                    } else if let fill = shape.fill {
                        layer.fill(path, with: .color(fill.captionColor))
                    }
                    if let stroke = shape.stroke {
                        layer.stroke(path, with: .color(stroke.captionColor), lineWidth: CGFloat(state.strokeWidth))
                    }
                }
                let title = part.title
                let words = part.graphic?.counter?.text(atClipTime: .zero, clipDuration: length) ?? title.text
                let label = Text(verbatim: words)
                    .font(.custom(title.fontName, fixedSize: frame.height * CGFloat(title.size)))
                    .foregroundColor(title.color.captionColor)
                context.draw(label, at: CGPoint(x: x + frame.midX, y: y + frame.midY))
            }
        }
        .background(LinearGradient(colors: [.indigo.opacity(0.55), .black, .teal.opacity(0.32)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .clipped()
        .accessibilityHidden(true)
    }

    private static func bounds(_ parts: [TemplatePart], frame: CGRect, time: EditorCore.Time) -> CGRect {
        var box = CGRect.null
        for part in parts {
            let x = frame.width * CGFloat(part.transform.x)
            let y = frame.height * CGFloat(part.transform.y)
            for shape in part.graphic?.shapes ?? [] {
                let s = shape.state(at: time, clipProgress: 0.5,
                                    frameWidth: Double(frame.width), frameHeight: Double(frame.height))
                let local = outline(shape, state: s).boundingRect
                let rotated = local.applying(CGAffineTransform(rotationAngle: CGFloat(s.rotation) * .pi / 180))
                box = box.union(rotated.offsetBy(dx: x + CGFloat(s.centerX), dy: y + CGFloat(s.centerY)))
            }
            if !part.title.text.isEmpty || part.graphic?.counter != nil {
                let height = CGFloat(part.title.size) * frame.height
                let lines = part.title.text.split(separator: "\n")
                let count = lines.map(\.count).max() ?? 4
                let width = min(frame.width, height * CGFloat(count) * 0.68)
                let block = height * CGFloat(max(1, lines.count)) * 1.2
                box = box.union(CGRect(x: frame.midX + x - width / 2, y: frame.midY + y - block / 2,
                                       width: width, height: block))
            }
        }
        return box
    }

    private static func outline(_ shape: GraphicShape, state: ShapeState) -> Path {
        let w = CGFloat(state.width), h = CGFloat(state.height)
        let box = CGRect(x: -w / 2, y: -h / 2, width: w * CGFloat(state.reveal), height: h)
        if shape.kind == .ellipse { return Path(ellipseIn: box) }
        let points = shape.outline(width: state.width, height: state.height)
        if !points.isEmpty {
            return Path { path in
                path.addLines(points.map { CGPoint(x: $0.x, y: $0.y) })
                if !shape.kind.isOpen { path.closeSubpath() }
            }
        }
        return Path(roundedRect: box, cornerRadius: CGFloat(state.cornerRadius))
    }
}
