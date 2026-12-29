import EditorCore
import SwiftUI

struct GradeWheel: View {
    private enum Band: String, CaseIterable {
        case lift = "Lift", gamma = "Gamma", gain = "Gain"
    }

    let model: EditorModel
    @Binding var grade: ColorGrade
    @State private var band = Band.lift
    @State private var neutralHue = 0.0

    private var wheel: Binding<ColorWheel> {
        switch band {
        case .lift: return $grade.lift
        case .gamma: return $grade.gamma
        case .gain: return $grade.gain
        }
    }

    private var hue: Double {
        let puck = wheel.wrappedValue.puck
        return puck.strength == 0 ? neutralHue : puck.hue
    }

    var body: some View {
        let puck = wheel.wrappedValue.puck
        Picker("Wheel", selection: $band) {
            ForEach(Band.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .gradingMenu(Text(band.rawValue))
        .accessibilityLabel("Wheel")
        GeometryReader { area in
            let side = min(area.size.width, area.size.height)
            let radius = side / 2
            let angle = puck.hue * .pi / 180
            let hues = (0...6).map { Color(hue: Double($0) / 6, saturation: 1, brightness: 1) }
            Circle()
                .fill(AngularGradient(colors: hues, center: .center))
                .overlay(Circle().fill(RadialGradient(colors: [.gray, .clear], center: .center,
                                                       startRadius: 0, endRadius: radius)))
                .overlay {
                    Circle().strokeBorder(.white, lineWidth: 3)
                        .background(.black.opacity(0.65), in: Circle())
                        .frame(width: 16, height: 16)
                        .offset(x: cos(angle) * puck.strength * radius, y: sin(angle) * puck.strength * radius)
                }
                .frame(width: side, height: side)
                .contentShape(Circle())
                .modifier(GradeDrag(model: model, name: band.rawValue) { point, _ in
                    let x = point.x - radius, y = point.y - radius
                    let degrees = atan2(y, x) * 180 / .pi
                    push(hue: degrees < 0 ? degrees + 360 : degrees, strength: hypot(x, y) / max(1, radius))
                })
                .accessibilityHidden(true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: 142)
        GradeSlider(model: model, label: "Colour angle", value: Binding(
            get: { hue }, set: { push(hue: $0, strength: puck.strength) }
        ), limits: 0...360, degrees: true)
        GradeSlider(model: model, label: "Colour strength", value: Binding(
            get: { puck.strength }, set: { push(hue: hue, strength: $0) }
        ))
        GradeSlider(model: model, label: "Luma", value: wheel.luma, limits: -1...1)
        GradeAction(title: "Reset \(band.rawValue)") { wheel.wrappedValue = .neutral }
            .disabled(wheel.wrappedValue.isNeutral)
    }

    private func push(hue: Double, strength: Double) {
        neutralHue = hue
        wheel.wrappedValue = ColorWheel(hue: hue, strength: strength, luma: wheel.wrappedValue.luma)
    }
}

struct GradeDrag: ViewModifier {
    let model: EditorModel
    let name: String
    let update: (CGPoint, Bool) -> Void
    @State private var editing = false
    @GestureState private var active = false

    func body(content: Content) -> some View {
        content.gesture(DragGesture(minimumDistance: 0)
            .updating($active) { _, state, _ in state = true }
            .onChanged { drag in
                let first = !editing
                if first {
                    guard !model.isDragging else { return }
                    model.player.pause()
                    model.beginDrag()
                    editing = true
                }
                update(drag.location, first)
            }
            .onEnded { _ in finish() })
            .onChange(of: active) { _, dragging in if !dragging { finish() } }
            .onDisappear { finish() }
    }

    private func finish() {
        guard editing else { return }
        editing = false
        model.endDrag(name)
    }
}
