import EditorCore
import SwiftUI

struct GradeCurve: View {
    private enum Channel: String, CaseIterable {
        case luma = "Luma", red = "Red", green = "Green", blue = "Blue", hue = "Hue vs saturation"

        var tint: Color {
            switch self {
            case .luma, .hue: return .white
            case .red: return .red
            case .green: return .green
            case .blue: return .blue
            }
        }
    }

    let model: EditorModel
    @Binding var curves: ColorCurves
    @State private var channel = Channel.luma
    @State private var selection = 1

    private var points: [CurvePoint] {
        let saved: [CurvePoint]
        switch channel {
        case .luma: saved = curves.luma.points
        case .red: saved = curves.red.points
        case .green: saved = curves.green.points
        case .blue: saved = curves.blue.points
        case .hue: saved = curves.hueVsSaturation.points
        }
        guard saved.isEmpty else { return saved }
        if channel == .hue { return (0..<6).map { CurvePoint(Double($0) / 6, 1) } }
        return [CurvePoint(0, 0), CurvePoint(0.5, 0.5), CurvePoint(1, 1)]
    }

    private func apply(_ edited: [CurvePoint]) {
        switch channel {
        case .luma: curves.luma.points = edited
        case .red: curves.red.points = edited
        case .green: curves.green.points = edited
        case .blue: curves.blue.points = edited
        case .hue: curves.hueVsSaturation.points = edited
        }
    }

    var body: some View {
        let current = points
        let index = min(selection, current.count - 1)
        let ceiling = channel == .hue ? 2.0 : 1.0
        Picker("Channel", selection: $channel) {
            ForEach(Channel.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.menu)
        .frame(minHeight: 44)
        .onChange(of: channel) { _, _ in selection = 1 }
        graph(current, index: index, ceiling: ceiling)
        Text("Drag a point or tap the graph to add one.").font(.caption).foregroundStyle(.secondary)
        HStack(spacing: 0) {
            Picker("Point", selection: Binding(get: { index }, set: { selection = $0 })) {
                ForEach(current.indices, id: \.self) { Text("\($0 + 1)").tag($0) }
            }
            .pickerStyle(.menu)
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityLabel("Curve point")
            Spacer(minLength: 0)
            Button { insertPoint(current) } label: {
                Image(systemName: "plus").frame(width: 44, height: 44)
            }
            .disabled(current.count >= ToneCurve.maxPoints)
            .accessibilityLabel("Add curve point")
            Button {
                var copy = current
                copy.remove(at: index)
                selection = max(0, index - 1)
                apply(copy)
            } label: {
                Image(systemName: "minus").frame(width: 44, height: 44)
            }
            .disabled(current.count <= 2)
            .accessibilityLabel("Remove curve point")
        }
        GradeSlider(model: model, label: channel == .hue ? "Hue angle" : "Input", value: Binding(
            get: { current[index].x * (channel == .hue ? 360 : 1) },
            set: { move(index, x: $0 / (channel == .hue ? 360 : 1), y: current[index].y) }
        ), limits: channel == .hue ? 0...360 : 0...1, degrees: channel == .hue)
        GradeSlider(model: model, label: channel == .hue ? "Saturation scale" : "Output", value: Binding(
            get: { current[index].y },
            set: { move(index, x: current[index].x, y: $0) }
        ), limits: 0...ceiling)
        Button("Reset curve") { apply([]) }.frame(minHeight: 44)
    }

    private func graph(_ current: [CurvePoint], index: Int, ceiling: Double) -> some View {
        GeometryReader { area in
            let width = max(1, area.size.width - 18)
            let height = max(1, area.size.height - 18)
            let hue = channel == .hue
            Canvas { context, _ in
                var grid = Path()
                for step in 0...4 {
                    let x = width * CGFloat(step) / 4 + 9
                    let y = height * CGFloat(step) / 4 + 9
                    grid.move(to: CGPoint(x: x, y: 9))
                    grid.addLine(to: CGPoint(x: x, y: height + 9))
                    grid.move(to: CGPoint(x: 9, y: y))
                    grid.addLine(to: CGPoint(x: width + 9, y: y))
                }
                context.stroke(grid, with: .color(.white.opacity(0.18)), lineWidth: 1)
                let values = hue ? HueCurve(points: current).baked(count: 96)
                                 : ToneCurve(points: current).baked(count: 97)
                var path = Path()
                for i in 0...96 {
                    let v = CGFloat(values[i % values.count] / ceiling)
                    let x: CGFloat = 9 + width * (CGFloat(i) / CGFloat(96))
                    let point = CGPoint(x: x, y: 9 + height * (1 - v))
                    if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                context.stroke(path, with: .color(channel.tint), lineWidth: 2)
                for (i, p) in current.enumerated() {
                    let dot = CGRect(x: 3 + CGFloat(p.x) * width, y: 3 + height * CGFloat(1 - p.y / ceiling),
                                     width: 12, height: 12)
                    let handle = Path(ellipseIn: dot)
                    context.fill(handle, with: .color(i == index ? .orange : .black))
                    context.stroke(handle, with: .color(.white), lineWidth: 2)
                }
            }
            .background {
                if hue {
                    LinearGradient(colors: (0...6).map { Color(hue: Double($0) / 6, saturation: 1, brightness: 0.42) },
                                   startPoint: .leading, endPoint: .trailing)
                } else { Color.black }
            }
            .contentShape(Rectangle())
            .modifier(GradeDrag(model: model, name: "Colour curve") { p, first in
                let x = Double((p.x - 9) / width)
                let y = max(0, min(ceiling, Double(1 - (p.y - 9) / height) * ceiling))
                if first {
                    let input = min(hue ? 0.9999 : 1, max(0, x))
                    let distances = current.map { point in
                        hypot((point.x - input) * Double(width), (point.y - y) * Double(height) / ceiling)
                    }
                    let nearest = distances.indices.min { distances[$0] < distances[$1] } ?? 0
                    if distances[nearest] <= 22 || current.count >= ToneCurve.maxPoints {
                        selection = nearest
                        return
                    }
                    if let aligned = current.firstIndex(where: { abs($0.x - input) < 0.0001 }) {
                        selection = aligned
                        move(aligned, x: input, y: y)
                        return
                    }
                    var copy = current
                    let location = copy.firstIndex { $0.x > input } ?? copy.count
                    selection = location
                    copy.insert(CurvePoint(input, y), at: location)
                    apply(copy)
                } else {
                    move(selection, x: x, y: y)
                }
            })
            .accessibilityHidden(true)
        }
        .frame(height: 164)
    }

    private func move(_ index: Int, x: Double, y: Double) {
        var copy = points
        guard copy.indices.contains(index) else { return }
        // Keep the selected point between its neighbours, including across red on the hue curve.
        let low = index == 0 ? 0 : copy[index - 1].x + 0.0001
        let high = index == copy.count - 1 ? (channel == .hue ? 0.9999 : 1) : copy[index + 1].x - 0.0001
        copy[index] = CurvePoint(low <= high ? min(high, max(low, x)) : copy[index].x, y)
        apply(copy)
    }

    private func insertPoint(_ current: [CurvePoint]) {
        var copy = current
        var position = 0, gap = 0.0, left = 0.0
        for i in 0...copy.count {
            let right = i < copy.count ? copy[i].x : 1
            if right - left > gap {
                gap = right - left
                position = i
            }
            left = right
        }
        let x = (position == 0 ? 0 : copy[position - 1].x) + gap / 2
        let y = channel == .hue ? HueCurve(points: copy).value(atHue: x) : ToneCurve(points: copy).value(at: x)
        selection = position
        copy.insert(CurvePoint(x, y), at: position)
        apply(copy)
    }
}
