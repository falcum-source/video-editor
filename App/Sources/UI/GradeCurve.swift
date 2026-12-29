import EditorCore
import SwiftUI

struct GradeCurve: View {
    private var tint: Color {
        switch channel {
        case .red: .red
        case .green: .green
        case .blue: .blue
        default: .white
        }
    }

    let model: EditorModel
    @Binding var curves: ColorCurves
    @State private var channel = GradeCurveChannel.luma
    @State private var selection = 1

    private var points: [CurvePoint] {
        let saved = curves[keyPath: channel.path]
        return saved.isEmpty ? channel.defaults : saved
    }

    private func apply(_ edited: [CurvePoint]) {
        curves[keyPath: channel.path] = edited
    }

    private var tabs: some View {
        HStack(spacing: 2) {
            Menu {
                ForEach(GradeCurveChannel.allCases, id: \.self) { item in
                    Button {
                        channel = item
                    } label: {
                        if item == channel { Label(item.rawValue, systemImage: "checkmark") }
                        else { Text(item.rawValue) }
                    }
                    .accessibilityIdentifier("grade.curves.choose.\(item.rawValue)")
                }
            } label: {
                Image(systemName: "list.bullet").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Curve channels")
            .accessibilityValue(channel.rawValue)
            .accessibilityIdentifier("grade.curves.channel")
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(GradeCurveChannel.allCases, id: \.self) { item in
                            let selected = channel == item
                            Button { channel = item } label: {
                                Text(item.rawValue.replacingOccurrences(of: "saturation", with: "sat")
                                    .replacingOccurrences(of: "Saturation", with: "Sat"))
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 7)
                                    .frame(minWidth: 44, minHeight: 28)
                                    .foregroundStyle(selected ? Color.white : Studio.muted)
                                    .background(selected ? Studio.header : Color.clear, in: .rect(cornerRadius: 4))
                                    .overlay(alignment: .bottom) {
                                        if selected { Rectangle().fill(Studio.sky).frame(height: 2) }
                                    }
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(item.rawValue)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .id(item)
                        }
                    }
                }
                .onChange(of: channel) { _, target in
                    selection = 1
                    proxy.scrollTo(target, anchor: .center)
                }
            }
        }
        .disabled(model.isDragging)
    }

    var body: some View {
        let current = points
        let index = min(selection, current.count - 1)
        let ceiling = channel.ceiling
        tabs
        graph(current, index: index, ceiling: ceiling)
        Text("Drag a point or tap the graph to add one.").font(.caption).foregroundStyle(.secondary)
        let point = Picker("Point", selection: Binding(get: { index }, set: { selection = $0 })) {
            ForEach(current.indices, id: \.self) { Text("\($0 + 1)").tag($0) }
        }
        .gradingMenu(Text("\(index + 1)"))
        .accessibilityLabel("Curve point")
        .accessibilityIdentifier("grade.curves.point")
        let actions = HStack(spacing: 0) {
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
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) { point; Spacer(minLength: 0); actions }
            VStack(spacing: 0) { point; actions }
        }
        GradeSlider(model: model, label: channel.input, value: Binding(
            get: { current[index].x * (channel.wraps ? 360 : 1) },
            set: { move(index, x: $0 / (channel.wraps ? 360 : 1), y: current[index].y) }
        ), limits: channel.wraps ? 0...360 : 0...1, degrees: channel.wraps)
        GradeSlider(model: model, label: channel.output, value: Binding(
            get: { channel.display(current[index].y) },
            set: { move(index, x: current[index].x, y: channel.stored($0)) }
        ), limits: channel.range, degrees: channel == .hueShift)
        GradeAction(title: "Reset curve") { apply([]); selection = 1 }
            .disabled(curves[keyPath: channel.path].isEmpty)
    }

    private func graph(_ current: [CurvePoint], index: Int, ceiling: Double) -> some View {
        GeometryReader { area in
            let width = max(1, area.size.width - 18)
            let height = max(1, area.size.height - 18)
            let hue = channel.wraps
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
                let values = channel.samples(current, segments: 96)
                var path = Path()
                for i in 0...96 {
                    let v = CGFloat(values[i] / ceiling)
                    let x: CGFloat = 9 + width * (CGFloat(i) / CGFloat(96))
                    let point = CGPoint(x: x, y: 9 + height * (1 - v))
                    if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                context.stroke(path, with: .color(tint), lineWidth: 2)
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
                } else if channel.level {
                    LinearGradient(colors: channel == .lumaSat ? [.black, .white.opacity(0.32)] :
                        [.gray.opacity(0.5), .blue.opacity(0.54)], startPoint: .leading, endPoint: .trailing)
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
        let high = index == copy.count - 1 ? (channel.wraps ? 0.9999 : 1) : copy[index + 1].x - 0.0001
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
        let y = channel.value(copy, at: x)
        selection = position
        copy.insert(CurvePoint(x, y), at: position)
        apply(copy)
    }
}
