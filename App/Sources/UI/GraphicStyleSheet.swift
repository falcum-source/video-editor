import EditorCore
import SwiftUI

struct GraphicStyleSheet: View {
    @State var shape: GraphicShape
    let apply: (GraphicShape) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if !shape.kind.isOpen {
                    Section("Fill") {
                        Toggle("Gradient", isOn: Binding(
                            get: { shape.gradient != nil },
                            set: { shape.gradient = $0 ? GraphicGradient(colors: [shape.fill ?? .white, .black]) : nil }
                        ))
                        if let gradient = Binding($shape.gradient) {
                            ForEach(gradient.wrappedValue.colors.indices, id: \.self) { i in
                                ColorPicker("Colour \(i + 1)", selection: colour(gradient.colors[i]))
                            }
                            Toggle("Radial", isOn: gradient.radial)
                            if !gradient.wrappedValue.radial {
                                Stepper("Angle · \(Int(gradient.wrappedValue.angle.truncatingRemainder(dividingBy: 360)))°",
                                        value: gradient.angle, step: 5)
                            }
                        } else {
                            ColorPicker("Fill colour", selection: colour(Binding(
                                get: { shape.fill ?? .clear }, set: { shape.fill = $0 }
                            )))
                        }
                    }
                }
                Section("Edges") {
                    if !shape.kind.isOpen {
                        Toggle("Outline", isOn: Binding(get: { shape.stroke != nil }, set: { on in
                            shape.stroke = on ? .white : nil
                            // Never replace an animated stroke when switching the outline back on.
                            if on, shape.parameters[GraphicParameter.strokeWidth.rawValue] == nil {
                                shape.set(.strokeWidth, 0.005)
                            }
                        }))
                    }
                    if let stroke = Binding($shape.stroke) {
                        ColorPicker("Stroke colour", selection: colour(stroke))
                    }
                    Toggle("Shadow", isOn: Binding(
                        get: { shape.shadow != nil }, set: { shape.shadow = $0 ? GraphicShadow() : nil }
                    ))
                    if let shadow = Binding($shape.shadow) {
                        ColorPicker("Shadow colour", selection: colour(shadow.color))
                        amount("Softness", shadow.radius, 0...0.2)
                        amount("Shadow X", shadow.offsetX, -0.2...0.2)
                        amount("Shadow Y", shadow.offsetY, -0.2...0.2)
                    }
                }
                Section(shape.kind.title) {
                    if shape.kind == .polygon || shape.kind == .star {
                        Stepper("Sides · \(shape.sides)", value: $shape.sides, in: 3...24)
                    }
                    if shape.kind == .star { amount("Inner radius", $shape.innerRatio, 0.1...0.95) }
                    if shape.kind == .arrow { amount("Arrowhead", $shape.arrowHead, 0.05...0.5) }
                    Toggle("Reveal over clip duration", isOn: $shape.revealFollowsClip)
                }
            }
            .environment(\.defaultMinListRowHeight, 44)
            .navigationTitle("Shape style")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") { apply(shape); dismiss() }
                }
            }
        }
    }

    private func amount(_ label: String, _ amount: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        VStack {
            LabeledContent(label, value: amount.wrappedValue.formatted(.percent.precision(.fractionLength(0...1))))
            Slider(value: amount, in: range).frame(minHeight: 44).accessibilityLabel(label)
        }
    }

    private func colour(_ binding: Binding<RGBA>) -> Binding<Color> {
        Binding(get: {
            let rgba = binding.wrappedValue
            return Color(.sRGB, red: rgba.red, green: rgba.green, blue: rgba.blue, opacity: rgba.alpha)
        }, set: { colour in
            let rgba = colour.resolve(in: EnvironmentValues())
            binding.wrappedValue = RGBA(Double(rgba.red), Double(rgba.green), Double(rgba.blue), Double(rgba.opacity))
        })
    }
}
