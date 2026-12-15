import EditorCore
import SwiftUI

struct TitleInspector: View {
    @ObservedObject var model: EditorModel
    let clipID: UUID?
    @State private var content: TitleContent
    @State private var editing = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase

    private let fonts = ["HelveticaNeue-Bold", "AvenirNext-DemiBold", "Georgia", "Menlo-Bold", "Futura-Medium"]

    init(model: EditorModel, clipID: UUID? = nil, content: TitleContent = TitleContent(text: "")) {
        self.model = model
        self.clipID = clipID
        _content = State(initialValue: content)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Title text") {
                    TextEditor(text: $content.text)
                        .frame(minHeight: 88)
                        .accessibilityLabel("Title text")
                        .accessibilityIdentifier("title.text")
                }
                Section("Style") {
                    sample
                    Picker("Font", selection: $content.fontName) {
                        ForEach(fonts.contains(content.fontName) ? fonts : fonts + [content.fontName], id: \.self) { font in
                            Text(font.replacingOccurrences(of: "-", with: " ")).font(.custom(font, size: 17)).tag(font)
                        }
                    }
                    .frame(minHeight: 44)
                    LabeledContent("Size", value: content.size.formatted(.percent.precision(.fractionLength(0))))
                    Slider(value: $content.size, in: 0.01...1, step: 0.01)
                        .frame(minHeight: 44)
                        .accessibilityLabel("Title size")
                        .accessibilityValue(content.size.formatted(.percent))
                    Picker("Alignment", selection: $content.alignment) {
                        Text("Left").tag(EditorCore.TextAlignment.leading)
                        Text("Centre").tag(EditorCore.TextAlignment.center)
                        Text("Right").tag(EditorCore.TextAlignment.trailing)
                    }
                    .frame(minHeight: 44)
                    ColorPicker("Text colour", selection: colour($content.color))
                        .frame(minHeight: 44)
                    Toggle("Background", isOn: Binding(
                        get: { content.background.alpha > 0 },
                        set: { content.background = $0 ? .black : .clear }
                    ))
                    .frame(minHeight: 44)
                    if content.background.alpha > 0 {
                        ColorPicker("Background colour", selection: colour($content.background))
                            .frame(minHeight: 44)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(clipID == nil ? "Add title" : "Edit title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { save() }
                        .disabled(content.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .onChange(of: content) { _, value in
            guard let clipID, model.selection == clipID else { return }
            if !editing {
                model.beginDrag()
                editing = true
            }
            model.setSelectedTitle(value)
        }
        .onDisappear { cancelEdits() }
        .onChange(of: phase) { _, value in
            if value == .background { cancelEdits() }
        }
    }

    private var sample: some View {
        let alignment: SwiftUI.TextAlignment = content.alignment == .center ? .center :
            (content.alignment == .leading ? .leading : .trailing)
        return Text(content.text.isEmpty ? "Title" : content.text)
            .font(.custom(content.fontName, size: min(64, max(12, CGFloat(content.size) * 300))))
            .foregroundStyle(colour($content.color).wrappedValue)
            .multilineTextAlignment(alignment)
            .lineLimit(4)
            .padding(6)
            .background(colour($content.background).wrappedValue)
            .frame(maxWidth: .infinity, minHeight: 64)
            .background(Color.gray.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityLabel("Style sample")
    }

    private func colour(_ rgba: Binding<RGBA>) -> Binding<Color> {
        Binding(get: {
            let value = rgba.wrappedValue
            return Color(.sRGB, red: value.red, green: value.green, blue: value.blue, opacity: value.alpha)
        }, set: { color in
            let value = color.resolve(in: EnvironmentValues())
            rgba.wrappedValue = RGBA(Double(value.red), Double(value.green), Double(value.blue), Double(value.opacity))
        })
    }

    private func save() {
        if let clipID {
            guard model.selection == clipID else { dismiss(); return }
            // Reapply the draft if the app went into the background while this sheet was open.
            model.setSelectedTitle(content)
            if editing {
                editing = false
                model.endDrag("Edit title")
            }
        } else {
            // Wait until Done so cancelling a new title leaves no empty clip or undo step.
            guard model.addTitle(content) else { dismiss(); return }
            if let clip = model.selectedClip { model.editorSeek(clip.start) }
        }
        dismiss()
    }

    private func cancelEdits() {
        guard editing else { return }
        editing = false
        model.cancelDrag()
    }
}
