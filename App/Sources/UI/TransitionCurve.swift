import EditorCore
import SwiftUI

struct TransitionCurve: View {
    @Binding var easing: Easing
    let defaultCurve: Easing
    let close: () -> Void
    @GestureState private var handle: Int?

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Button("Default") { easing = defaultCurve }
                    .frame(minHeight: 44)
                Spacer()
                Text("Transition easing").font(.subheadline.bold())
                Spacer()
                Button("Done", action: close).frame(minWidth: 44, minHeight: 44)
            }
            Picker("Curve", selection: $easing) {
                ForEach(Easing.presets, id: \.self) { preset in
                    Text(preset.title).tag(preset)
                }
                if easing.isCustom { Text("Custom").tag(easing) }
            }
            .pickerStyle(.menu)
            .accessibilityLabel("Curve preset")
            .accessibilityIdentifier("transition.curvePreset")
            .frame(minHeight: 44)
            if let points = easing.controlPoints {
                graph(points)
                Text("Drag either handle. Progress is limited to 0–100%.")
                    .foregroundStyle(Studio.muted).font(.caption)
                DisclosureGroup {
                    coordinate("Start time", \.x1, 0...1)
                    coordinate("Start progress", \.y1, Easing.handleY)
                    coordinate("End time", \.x2, 0...1)
                    coordinate("End progress", \.y2, Easing.handleY)
                } label: {
                    Text("Handle values").frame(minHeight: 44)
                }
            } else {
                Text("Hold cuts directly to the next picture halfway through.")
                    .frame(minHeight: 88)
            }
        }
        .padding(.horizontal, 14)
        .font(.footnote)
        .tint(Studio.sky)
    }

    private func coordinate(_ label: String, _ path: WritableKeyPath<EasingControlPoints, Double>,
                            _ range: ClosedRange<Double>) -> some View {
        let binding = Binding<Double>(get: { easing.controlPoints?[keyPath: path] ?? 0 }, set: { value in
            guard var points = easing.controlPoints else { return }
            points[keyPath: path] = value
            easing = Easing(controlPoints: points)
        })
        return HStack {
            Text(label)
            Slider(value: binding, in: range, step: 0.01)
                .accessibilityLabel(label)
                .frame(minHeight: 44)
            Text(binding.wrappedValue.formatted(.percent)).monospacedDigit()
        }
    }

    private func graph(_ points: EasingControlPoints) -> some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width - 44)
            let height = max(1, geo.size.height - 44)
            let first = CGPoint(x: 22 + width * CGFloat(points.x1), y: 22 + height * CGFloat(2 - points.y1) / 3)
            let second = CGPoint(x: 22 + width * CGFloat(points.x2), y: 22 + height * CGFloat(2 - points.y2) / 3)
            Canvas { context, _ in
                let low = CGPoint(x: 22, y: 22 + height * 2 / 3)
                let high = CGPoint(x: 22 + width, y: 22 + height / 3)
                let band = CGRect(x: 22, y: high.y, width: width, height: height / 3)
                context.fill(Path(band), with: .color(Studio.header))
                var guides = Path()
                guides.move(to: low)
                guides.addLine(to: first)
                guides.move(to: high)
                guides.addLine(to: second)
                context.stroke(guides, with: .color(Studio.gold), lineWidth: 1.5)
                var path = Path()
                path.move(to: low)
                for i in 1...100 {
                    let x = Double(i) / 100
                    let y = TransitionKind.ease(x, easing)
                    path.addLine(to: CGPoint(x: 22 + width * CGFloat(x), y: low.y - height * CGFloat(y) / 3))
                }
                context.stroke(path, with: .color(Studio.sky), lineWidth: 2)
                for point in [first, second] {
                    let dot = CGRect(x: point.x - 7, y: point.y - 7, width: 14, height: 14)
                    context.fill(Path(ellipseIn: dot), with: .color(Studio.gold))
                }
            }
            .background(Studio.canvas, in: .rect(cornerRadius: 6))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($handle) { drag, active, _ in
                    guard active == nil else { return }
                    let p = drag.startLocation
                    let a = hypot(first.x - p.x, first.y - p.y)
                    let b = hypot(second.x - p.x, second.y - p.y)
                    active = min(a, b) <= 22 ? (a <= b ? 1 : 2) : 0
                }
                .onChanged { drag in
                    guard let handle, handle != 0 else { return }
                    var p = points
                    let x = Double((drag.location.x - 22) / width)
                    let y = 2 - 3 * Double((drag.location.y - 22) / height)
                    if handle == 1 { p.x1 = x; p.y1 = y }
                    else { p.x2 = x; p.y2 = y }
                    easing = Easing(controlPoints: p)
                })
            .accessibilityHidden(true)
        }
        .frame(height: 180)
    }
}
