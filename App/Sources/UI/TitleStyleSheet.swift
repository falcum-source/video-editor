import EditorCore
import SwiftUI

struct TitleStyleButton: View {
    @ObservedObject var model: EditorModel
    let clipID: UUID
    let title: TitleContent
    @State private var presented = false

    var body: some View {
        Button {
            model.player.pause()
            presented = true
        } label: {
            Label("Title style", systemImage: "paintpalette").frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(StudioButton())
        .sheet(isPresented: $presented) {
            TitleStyleSheet(look: title, rate: model.project.settings.frameRate) { look in
                guard model.selection == clipID else { return }
                model.setSelectedTitleLook(look)
            }
        }
    }
}

struct TitleStyleSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var look: TitleContent
    let rate: FrameRate
    let apply: (TitleContent) -> Void

    init(look: TitleContent, rate: FrameRate, apply: @escaping (TitleContent) -> Void) {
        _look = State(initialValue: look)
        self.rate = rate
        self.apply = apply
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                CaptionSample(look: look, animate: true)
                    .frame(height: 76)
                Form {
                    Section {
                        DisclosureGroup("Presets") {
                            CaptionStyles(selected: nil) { preset in
                                look = look.withLook(of: preset.style.title)
                            }
                        }
                    }
                    typography
                    decoration
                    animationSettings
                }
                .environment(\.defaultMinListRowHeight, 44)
            }
            .navigationTitle("Title style")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        // Only the finished look reaches the model, so Apply makes one undo step.
                        apply(look)
                        dismiss()
                    }
                }
            }
        }
    }

    private var typography: some View {
        Section("Type") {
            Picker("Font", selection: $look.fontName) {
                if !TitleFont.choices.contains(where: { $0.id == look.fontName }) {
                    Text(look.fontName).tag(look.fontName)
                }
                ForEach(TitleFont.choices) { font in
                    Text(font.name).font(.custom(font.postScriptName, size: 17)).tag(font.postScriptName)
                }
            }
            amount("Size", $look.size, 0.01...1)
            ColorPicker("Text colour", selection: colour($look.color))
            Toggle("Uppercase", isOn: $look.uppercase)
            Picker("Alignment", selection: $look.alignment) {
                Text("Left").tag(EditorCore.TextAlignment.leading)
                Text("Centre").tag(EditorCore.TextAlignment.center)
                Text("Right").tag(EditorCore.TextAlignment.trailing)
            }
        }
    }

    @ViewBuilder
    private var decoration: some View {
        Section("Background") {
            Picker("Shape", selection: Binding(
                get: { look.background.alpha == 0 ? TitleBackgroundStyle.none : look.backgroundStyle },
                set: { style in
                    look.backgroundStyle = style
                    if style != .none, look.background.alpha == 0 { look.background = RGBA(0, 0, 0, 0.7) }
                }
            )) {
                ForEach(TitleBackgroundStyle.allCases, id: \.self) { shape in
                    Text(shape.title).tag(shape)
                }
            }
            if look.backgroundStyle != .none, look.background.alpha > 0 {
                ColorPicker("Box colour", selection: colour($look.background))
            }
        }
        Section("Edges") {
            optionalColour("Outline", $look.outline, .black)
            if look.outline != nil { amount("Thickness", $look.outlineWidth, 0...0.5) }
            optionalColour("Shadow", $look.shadow, RGBA(0, 0, 0, 0.8))
            if look.shadow != nil {
                amount("Softness", $look.shadowRadius, 0...2)
                amount("Shadow X", $look.shadowOffsetX, -1...1)
                amount("Shadow Y", $look.shadowOffsetY, -1...1)
            }
        }
        Section("Words") {
            optionalColour("Highlight", $look.highlight, RGBA(1, 0.9, 0.1))
            optionalColour("Word box", $look.highlightBackground, RGBA(0.55, 0.25, 0.95))
            optionalColour("Emphasis", $look.emphasisColor, RGBA(1, 0.5, 0.3))
        }
    }

    private var animationSettings: some View {
        Section("Animation") {
            Picker("Entrance", selection: $look[dynamicMember: \TitleContent.animation.inStyle]) {
                ForEach(TextAnimationStyle.allCases, id: \.self) { style in Text(style.title).tag(style) }
            }
            if look.animation.inStyle == .typewriter, !look.words.isEmpty {
                Text("Typing follows the recorded speech.").font(.footnote)
            } else if look.animation.inStyle != .none {
                let perWord = look.animation.inStyle.isPerWord && look.animation.inStyle != .typewriter
                duration(perWord ? "Each word" : "Entrance", $look[dynamicMember: \TitleContent.animation.inDuration], perWord: perWord)
            }
            Picker("Exit", selection: $look[dynamicMember: \TitleContent.animation.outStyle]) {
                ForEach(TextOutStyle.allCases, id: \.self) { style in Text(style.title).tag(style) }
            }
            if look.animation.outStyle != .none {
                duration("Exit", $look[dynamicMember: \TitleContent.animation.outDuration])
            }
        }
    }

    private func duration(_ name: String, _ time: Binding<EditorCore.Time>, perWord: Bool = false) -> some View {
        let limit = rate.frameIndex(at: EditorCore.Time(seconds: perWord ? 0.4 : 10))
        let frames = Binding<Int64>(
            get: { min(limit, rate.frameIndex(at: rate.snap(time.wrappedValue))) },
            set: { time.wrappedValue = rate.time(ofFrame: $0) }
        )
        return Stepper("\(name) · \(frames.wrappedValue) frames", value: frames,
                       in: 0...limit)
    }

    private func amount(_ name: String, _ binding: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        VStack {
            LabeledContent(name, value: binding.wrappedValue.formatted(.percent.precision(.fractionLength(0))))
            Slider(value: binding, in: range, step: 0.01)
                .frame(minHeight: 44)
                .accessibilityLabel(name)
                .accessibilityValue(binding.wrappedValue.formatted(.percent))
        }
    }

    @ViewBuilder
    private func optionalColour(_ name: String, _ value: Binding<RGBA?>, _ fallback: RGBA) -> some View {
        Toggle(name, isOn: Binding(
            get: { value.wrappedValue != nil },
            set: { value.wrappedValue = $0 ? fallback : nil }
        ))
        if value.wrappedValue != nil {
            ColorPicker("\(name) colour", selection: colour(Binding(
                get: { value.wrappedValue ?? fallback },
                set: { value.wrappedValue = $0 }
            )))
        }
    }

    private func colour(_ binding: Binding<RGBA>) -> Binding<Color> {
        Binding(get: { binding.wrappedValue.captionColor }, set: { color in
            let c = color.resolve(in: EnvironmentValues())
            binding.wrappedValue = RGBA(Double(c.red), Double(c.green), Double(c.blue), Double(c.opacity))
        })
    }
}
