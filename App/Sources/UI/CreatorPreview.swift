import EditorCore
import SwiftUI

struct CreatorPreview: View {
    let design: CreatorDesign
    let seconds: Int
    let animated: Bool
    var aspect: CGFloat = 16.0 / 9
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var started = Date()

    var body: some View {
        let layers = design.layers(aspect: Double(aspect))
        let duration = EditorCore.Time(seconds: Double(max(1, seconds)))
        Group {
            if animated && !reduceMotion {
                TimelineView(.animation(minimumInterval: 1.0 / 30)) { tick in
                    let elapsed = max(0, tick.date.timeIntervalSince(started))
                    let time = EditorCore.Time(seconds: elapsed.truncatingRemainder(dividingBy: duration.seconds))
                    frame(layers, at: time, duration: duration)
                }
                .onAppear { started = Date() }
            } else {
                frame(layers, at: duration.scaled(by: 0.5), duration: duration)
            }
        }
        .aspectRatio(aspect, contentMode: .fit)
        .background(LinearGradient(colors: [Color(red: 0.2, green: 0.25, blue: 0.32),
                                             Color(red: 0.08, green: 0.1, blue: 0.14)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .clipped()
        .accessibilityHidden(true)
    }

    private func frame(_ layers: [CreatorLayer], at time: EditorCore.Time, duration: EditorCore.Time) -> some View {
        Canvas { context, size in
            let w = size.width, h = size.height
            let fade = min(1, (duration - time).seconds / 0.4)
            for layer in layers {
                let t = layer.transform
                var part = context
                part.translateBy(x: (0.5 + CGFloat(t.x)) * w, y: (0.5 + CGFloat(t.y)) * h)
                part.rotate(by: .degrees(t.rotation))
                part.scaleBy(x: CGFloat(t.scale), y: CGFloat(t.scale))
                part.opacity = fade
                for shape in layer.graphic?.shapes ?? [] {
                    let state = shape.state(at: time, clipProgress: time.seconds / duration.seconds,
                                            frameWidth: Double(w), frameHeight: Double(h))
                    var drawing = part
                    drawing.translateBy(x: CGFloat(state.centerX) - w / 2, y: CGFloat(state.centerY) - h / 2)
                    Self.draw(shape, state, in: &drawing)
                }
                let title = layer.title
                guard !title.text.isEmpty else { continue }
                let state = title.layout(at: time, clipDuration: duration)
                let fontSize = h * CGFloat(title.size)
                part.opacity *= state.opacity
                part.translateBy(x: CGFloat(state.offsetX) * fontSize, y: CGFloat(state.offsetY) * fontSize)
                part.scaleBy(x: CGFloat(state.scale), y: CGFloat(state.scale))
                let label = Text(verbatim: title.displayText)
                    .font(.custom(title.fontName, fixedSize: fontSize))
                    .foregroundColor(title.color.captionColor)
                part.draw(label, at: .zero)
            }
        }
    }

    private static func draw(_ shape: GraphicShape, _ state: ShapeState, in context: inout GraphicsContext) {
        guard state.reveal > 0, state.opacity > 0 else { return }
        context.rotate(by: .degrees(state.rotation))
        context.opacity *= state.opacity
        let w = CGFloat(state.width), h = CGFloat(state.height)
        let box = CGRect(x: -w / 2, y: -h / 2, width: w, height: h)
        let path: Path
        switch shape.kind {
        case .ellipse: path = Path(ellipseIn: box)
        case .star:
            let points = shape.outline(width: state.width, height: state.height)
            path = Path { p in
                p.addLines(points.map { CGPoint(x: $0.x, y: $0.y) })
                p.closeSubpath()
            }
        default: path = Path(roundedRect: box, cornerRadius: CGFloat(state.cornerRadius))
        }
        if state.reveal < 1 {
            // Clip the full outline so the leading edge never changes shape as it appears.
            context.clip(to: Path(CGRect(x: box.minX, y: box.minY, width: w * CGFloat(state.reveal), height: h)))
        }
        if let fill = shape.fill { context.fill(path, with: .color(fill.captionColor)) }
        if let stroke = shape.stroke, state.strokeWidth > 0 {
            context.stroke(path, with: .color(stroke.captionColor), lineWidth: CGFloat(state.strokeWidth))
        }
    }
}
