import SwiftUI

/// A fixed scene gives white and dark lettering, transparent plates and edge
/// placements a useful reference. It never becomes part of the rendered clip.
struct TemplateBackdropView: View, Equatable {
    let backdrop: TemplateBackdrop

    var body: some View {
        Canvas { context, size in
            guard size.width > 0, size.height > 0 else { return }
            let frame = CGRect(origin: .zero, size: size)
            switch backdrop {
            case .black: context.fill(Path(frame), with: .color(.black))
            case .transparency:
                context.fill(Path(frame), with: .color(Color(white: 0.16)))
                var pattern = Path()
                let step: CGFloat = 12
                for y in 0..<Int(ceil(size.height / step)) {
                    for x in stride(from: y % 2, to: Int(ceil(size.width / step)), by: 2) {
                        pattern.addRect(CGRect(x: CGFloat(x) * step, y: CGFloat(y) * step, width: step, height: step))
                    }
                }
                context.fill(pattern, with: .color(Color(white: 0.24)))
            case .dusk, .daylight:
                landscape(in: &context, frame: frame, light: backdrop == .daylight)
            }
        }
        .accessibilityHidden(true)
    }

    private func landscape(in context: inout GraphicsContext, frame: CGRect, light: Bool) {
        let w = frame.width, h = frame.height
        func tint(_ code: Int) -> Color {
            Color(red: Double(code >> 16) / 255, green: Double((code >> 8) & 255) / 255,
                  blue: Double(code & 255) / 255)
        }
        let sky = light ? [0x6f99bf, 0xc3d6e5, 0xfed3ab, 0x679da8, 0x3d7c8f]
                        : [0x101932, 0x394374, 0xee936d, 0x5e6283, 0x171f3d]
        let levels: [CGFloat] = [0, 0.28, 0.52, 0.57, 1]
        let stops = zip(sky, levels).map { Gradient.Stop(color: tint($0), location: $1) }
        context.fill(Path(frame), with: .linearGradient(Gradient(stops: stops), startPoint: .zero,
                                                       endPoint: CGPoint(x: 0, y: h)))
        let sun = CGPoint(x: w * 0.672, y: h * 0.395)
        let r = min(w, h) * 0.085
        let halo = Gradient(colors: [tint(0xffceac).opacity(0.7), .clear])
        context.fill(Path(frame), with: .radialGradient(halo, center: sun, startRadius: r * 0.7, endRadius: r * 3.2))
        context.fill(Path(ellipseIn: CGRect(x: sun.x - r, y: sun.y - r, width: 2 * r, height: 2 * r)),
                     with: .color(tint(light ? 0xfff8e4 : 0xffdcac)))
        let ridges = light ? [0x748caa, 0x456387, 0x344f64] : [0x5d547b, 0x3e4268, 0x232c4e]
        let shore = h * 0.55
        for (index, color) in ridges.enumerated() {
            let n = CGFloat(index)
            var path = Path()
            path.move(to: CGPoint(x: 0, y: shore))
            for i in 0...160 {
                let t = CGFloat(i) / 160
                let base = 0.448 + n * 0.029 + sin(t * 11 + n * 1.8) * 0.031
                let ridge = base + cos(t * 22 + n * 1.8) * 0.019 + sin(t * 64 + n) * 0.007
                let y = ridge + sin(t * 135) * 0.002 - max(0, 0.35 - t) * 0.13
                path.addLine(to: CGPoint(x: t * w, y: min(shore, y * h)))
            }
            path.addLine(to: CGPoint(x: w, y: shore))
            path.closeSubpath()
            context.fill(path, with: .color(tint(color)))
            let mirror = CGAffineTransform(translationX: 0, y: shore * 2).scaledBy(x: 1, y: -1)
            context.fill(path.applying(mirror), with: .color(tint(color).opacity(0.35)))
        }
        var ripples = Path()
        for i in 1...31 {
            let t = CGFloat(i) / 31
            let x = sun.x + sin(t * 91) * t * w * 0.08
            let width = w * (0.008 + abs(sin(72 * t)) * 0.036)
            let y = shore + t * h * 0.35
            ripples.move(to: CGPoint(x: x, y: y))
            ripples.addLine(to: CGPoint(x: x + width, y: y))
        }
        context.stroke(ripples, with: .color(tint(0xffce98).opacity(0.58)), lineWidth: 0.7)
        var bank = Path()
        bank.move(to: CGPoint(x: 0, y: h))
        for i in 0...120 {
            let t = CGFloat(i) / 120
            let y = 0.645 + 0.34 * t + sin(t * 13.4) * 0.025 - max(0, sin(t * 7.5 - 5.2)) * 0.12
            bank.addLine(to: CGPoint(x: t * w, y: h * (y + sin(187 * t) * 0.004)))
        }
        bank.addLine(to: CGPoint(x: w, y: h))
        bank.closeSubpath()
        context.fill(bank, with: .color(tint(light ? 0x243f4e : 0x10182b)))
    }
}

struct TemplateSafeArea: View {
    var body: some View {
        Canvas { context, size in
            let frame = TemplateBackdrop.safeArea(in: size)
            let border = Path(frame)
            context.stroke(border, with: .color(.black.opacity(0.45)), style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
            context.stroke(border, with: .color(.white.opacity(0.9)), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
