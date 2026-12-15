import EditorCore
import SwiftUI

/// The gallery zooms in on the graphic. The settings page shows its position in the full project frame.
struct TemplateSample: View {
    let template: GraphicTemplate
    let options: TemplateOptions
    var aspect: CGFloat?
    var seconds = 10

    private var crop: (x: CGFloat, y: CGFloat, zoom: CGFloat) {
        guard aspect == nil else { return (0, 0, 1) }
        switch template {
        case .lowerThird: return (-0.22, 0.33, 2.1)
        case .subscribeButton: return (0.32, 0.36, 3.8)
        case .progressBar: return (0.10, 0.48, 4)
        case .countdown: return (0, 0, 2.5)
        case .killFeed: return (0.30, -0.40, 2.8)
        case .facecamFrame: return (-0.32, 0.26, 1.7)
        }
    }

    var body: some View {
        let ratio = aspect ?? (16.0 / 9)
        let parts = template.parts(options, aspect: Double(ratio))
        let duration = EditorCore.Time(seconds: Double(seconds))
        let focus = crop
        Canvas { context, size in
            let width = size.width * focus.zoom
            let height = width / ratio
            for part in parts {
                let x = size.width / 2 + (CGFloat(part.transform.x) - focus.x) * width
                let y = size.height / 2 + (CGFloat(part.transform.y) - focus.y) * height
                for shape in part.graphic?.shapes ?? [] {
                    // Sample after the entrance animation, with the progress bar partly filled.
                    let state = shape.state(at: EditorCore.Time(seconds: 0.5), clipProgress: 0.65,
                                            frameWidth: Double(width), frameHeight: Double(height))
                    let path = Self.outline(shape, state: state)
                    var layer = context
                    layer.translateBy(x: x + CGFloat(state.centerX) - width / 2,
                                      y: y + CGFloat(state.centerY) - height / 2)
                    if let fill = shape.fill { layer.fill(path, with: .color(fill.captionColor)) }
                    if let stroke = shape.stroke {
                        layer.stroke(path, with: .color(stroke.captionColor), lineWidth: max(1, CGFloat(state.strokeWidth)))
                    }
                }
                let title = part.title
                let words = part.graphic?.counter?.text(atClipTime: .zero, clipDuration: duration) ?? title.text
                let label = Text(verbatim: words)
                    .font(.custom(title.fontName, fixedSize: height * CGFloat(title.size)))
                    .foregroundColor(title.color.captionColor)
                context.draw(label, at: CGPoint(x: x, y: y))
            }
        }
        .background(LinearGradient(colors: [.indigo.opacity(0.55), .black, .teal.opacity(0.32)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .clipped()
        .accessibilityHidden(true)
    }

    private static func outline(_ shape: GraphicShape, state: ShapeState) -> Path {
        let w = CGFloat(state.width), h = CGFloat(state.height)
        let box = CGRect(x: -w / 2, y: -h / 2, width: w * CGFloat(state.reveal), height: h)
        if shape.kind == .ellipse { return Path(ellipseIn: box) }
        if shape.kind == .arrow {
            let points = shape.outline(width: state.width, height: state.height)
            return Path { path in
                path.addLines(points.map { CGPoint(x: $0.x, y: $0.y) })
            }
        }
        return Path(roundedRect: box, cornerRadius: CGFloat(state.cornerRadius))
    }
}
