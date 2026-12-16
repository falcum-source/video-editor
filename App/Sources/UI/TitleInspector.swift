import EditorCore
import SwiftUI

struct TitleInspector: View {
    @ObservedObject var model: EditorModel
    let clipID: UUID?
    @State private var content: TitleContent
    @State private var opening: Clip?
    @State private var previous: Clip?
    @State private var issue: String?
    @State private var editing = false
    @State private var shape: ShapeKind?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase

    private let fonts = ["HelveticaNeue-Bold", "AvenirNext-DemiBold", "Georgia", "Menlo-Bold", "Futura-Medium"]

    init(model: EditorModel, clipID: UUID? = nil, content: TitleContent = TitleContent(text: "")) {
        self.model = model
        self.clipID = clipID
        _content = State(initialValue: content)
        _opening = State(initialValue: clipID.flatMap { model.project.clip($0) })
    }

    var body: some View {
        NavigationStack {
            Form {
                if clipID == nil {
                    Menu {
                        Button("Text only") { shape = nil }
                        ForEach(ShapeKind.allCases, id: \.self) { kind in
                            Button(kind.title) { shape = kind }
                        }
                    } label: {
                        Label(shape?.title ?? "Add shape", systemImage: "square.on.circle")
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
                    }
                    .accessibilityLabel("Add shape")
                    .accessibilityValue(shape?.title ?? "Text only")
                }
                Section(hasGraphic ? "Title text (optional)" : "Title text") {
                    TextEditor(text: $content.text)
                        .frame(minHeight: 88)
                        .accessibilityLabel("Title text")
                        .accessibilityIdentifier("title.text")
                    if let issue {
                        Text(issue).font(.footnote).foregroundStyle(.orange)
                    }
                }
                Section("Style") {
                    if hasGraphic && content.text.isEmpty {
                        Text("Open Effect Controls to style and animate the shape.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        sample
                    }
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
                        .disabled(issue != nil || (!hasGraphic && content.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
                }
            }
        }
        .onChange(of: content) { _, value in
            if clipID != nil { _ = preview(value) }
        }
        .onDisappear { cancelEdits() }
        .onChange(of: phase) { _, value in
            if value == .background { cancelEdits() }
        }
    }

    private var hasGraphic: Bool {
        shape != nil || (clipID != nil && model.selectedGraphic?.shapes.isEmpty == false)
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

    private func preview(_ draft: TitleContent) -> Bool {
        guard let clipID, let opening, opening.id == clipID, model.selection == clipID,
              model.isDragging == editing else {
            issue = CaptionDraft.Issue.changed.localizedDescription
            return false
        }
        do {
            let result = try CaptionDraft.titleEdit(draft, original: opening, previous: previous, live: model.selectedClip)
            if !editing {
                model.beginDrag()
                editing = true
            }
            model.setSelectedTitle(result)
            previous = model.selectedClip
            issue = nil
            return true
        } catch {
            issue = error.localizedDescription
            return false
        }
    }

    private func save() {
        if clipID != nil {
            // Recheck even after the app backgrounded and cancelled live edits.
            guard preview(content) else { return }
            if editing {
                editing = false
                model.endDrag("Edit title")
            }
        } else {
            // Wait until Done so cancelling a new title leaves no empty clip or undo step.
            if let shape {
                let graphic = GraphicContent.shape(shape, fill: RGBA(0.14, 0.43, 0.78))
                guard model.addGraphic(graphic, title: content) else { dismiss(); return }
            } else {
                guard model.addTitle(content) else { dismiss(); return }
            }
            if let clip = model.selectedClip { model.editorSeek(clip.start) }
        }
        dismiss()
    }

    private func cancelEdits() {
        guard editing else { return }
        editing = false
        previous = nil
        model.cancelDrag()
    }
}
