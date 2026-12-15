import EditorCore
import SwiftUI

struct GraphicTemplateBrowser: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var creators = false

    var body: some View {
        NavigationStack {
            ScrollView {
                Picker("Template collection", selection: $creators) {
                    Text("Essentials").tag(false)
                    Text("Creators").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(minHeight: 44)
                .padding(.horizontal, 12)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 144), spacing: 10)], spacing: 10) {
                    if creators {
                        ForEach(CreatorPreset.allCases, id: \.self) { preset in
                            NavigationLink {
                                CreatorSettings(model: model, preset: preset) { dismiss() }
                            } label: {
                                card(preset.title) {
                                    CreatorPreview(design: CreatorDesign(preset: preset), seconds: 5, animated: false)
                                }
                            }
                            .accessibilityLabel(preset.title)
                            .accessibilityIdentifier("creator.\(preset.rawValue)")
                        }
                    } else {
                        ForEach(EditorModel.graphicTemplates, id: \.self) { template in
                            NavigationLink {
                                TemplateSettings(model: model, template: template) { dismiss() }
                            } label: {
                                card(template.title) {
                                    TemplateSample(template: template, options: .defaults(for: template))
                                        .aspectRatio(2, contentMode: .fit)
                                }
                            }
                            .accessibilityLabel(template.title)
                        }
                    }
                }
                .buttonStyle(.plain)
                .padding(12)
            }
            .background(Color(red: 0.106, green: 0.118, blue: 0.149))
            .navigationTitle("Graphic templates")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func card(_ title: String, @ViewBuilder sample: () -> some View) -> some View {
        VStack(spacing: 0) {
            sample()
            HStack {
                Text(title).font(.caption.weight(.semibold))
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
            }
            .padding(10)
        }
        .background(Color(red: 0.137, green: 0.153, blue: 0.196))
        .clipShape(.rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.1)) }
    }
}

private struct TemplateSettings: View {
    @ObservedObject var model: EditorModel
    let template: GraphicTemplate
    let close: () -> Void
    @State private var options: TemplateOptions
    @State private var seconds: Int
    @State private var toEnd: Bool
    @State private var nest = false
    @State private var failure: String?

    init(model: EditorModel, template: GraphicTemplate, close: @escaping () -> Void) {
        self.model = model
        self.template = template
        self.close = close
        _options = State(initialValue: .defaults(for: template))
        _seconds = State(initialValue: Int((template.defaultDuration ?? Project.stillDuration).seconds))
        _toEnd = State(initialValue: template.defaultDuration == nil)
    }

    var body: some View {
        let settings = model.project.settings
        let aspect = CGFloat(settings.width) / CGFloat(max(1, settings.height))
        Form {
            Section {
                TemplateSample(template: template, options: options, aspect: aspect, seconds: seconds)
                    .aspectRatio(aspect, contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: 240)
                    .listRowInsets(EdgeInsets())
            }
            Section {
                fields
                if template != .subscribeButton {
                    ColorPicker("Accent colour", selection: accent, supportsOpacity: false)
                }
            }
            .listRowBackground(Color(red: 0.137, green: 0.153, blue: 0.196))
            Section("At the playhead") {
                if template.defaultDuration == nil {
                    Toggle("To end of sequence (at least 5 s)", isOn: $toEnd)
                }
                if !toEnd {
                    Stepper("Duration · \(seconds) s", value: $seconds, in: 1...600)
                }
                Toggle("Keep together as one clip", isOn: $nest)
                if let failure { Text(failure).foregroundStyle(.orange) }
            }
            .listRowBackground(Color(red: 0.137, green: 0.153, blue: 0.196))
        }
        .scrollContentBackground(.hidden)
        .background(Color(red: 0.106, green: 0.118, blue: 0.149))
        .environment(\.defaultMinListRowHeight, 44)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(template.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") { add() }
                    .accessibilityLabel("Add template")
                    .disabled(!model.isOpen || model.isImporting)
            }
        }
    }

    @ViewBuilder private var fields: some View {
        switch template {
        case .lowerThird:
            field("Name", $options.text)
            field("Role", $options.detail)
        case .killFeed:
            field("First player", $options.text)
            field("Second player", $options.detail)
        case .subscribeButton, .facecamFrame:
            field("Label", $options.text)
        case .countdown, .progressBar:
            EmptyView()
        }
        if template != .progressBar {
            Picker("Font", selection: $options.fontName) {
                ForEach(TitleFont.choices) { font in
                    Text(font.name).font(.custom(font.postScriptName, size: 16)).tag(font.postScriptName)
                }
            }
        }
    }

    private func field(_ name: String, _ value: Binding<String>) -> some View {
        LabeledContent(name) {
            TextField(name, text: value)
                .multilineTextAlignment(.trailing)
                .frame(minHeight: 44)
                .accessibilityLabel(name)
        }
    }

    private var accent: Binding<Color> {
        Binding(get: { options.accent.captionColor }, set: { color in
            let value = color.resolve(in: EnvironmentValues())
            options.accent = RGBA(Double(value.red), Double(value.green), Double(value.blue))
        })
    }

    private func add() {
        let duration = toEnd ? nil : EditorCore.Time(seconds: Double(seconds))
        guard model.addTemplate(template, options: options, duration: duration, nest: nest) else {
            failure = model.message ?? "Couldn’t add the template here."
            model.message = nil
            return
        }
        close()
    }
}
