import EditorCore
import SwiftUI
import UIKit

struct CreatorSettings: View {
    @ObservedObject var model: EditorModel
    let close: () -> Void
    @Environment(\.verticalSizeClass) private var verticalSize
    @State private var design: CreatorDesign
    @State private var seconds = 5
    @State private var nest = false
    @State private var failed = false

    init(model: EditorModel, preset: CreatorPreset, close: @escaping () -> Void) {
        self.model = model
        self.close = close
        _design = State(initialValue: CreatorDesign(preset: preset))
    }

    var body: some View {
        let settings = model.project.settings
        let aspect = CGFloat(settings.width) / CGFloat(max(1, settings.height))
        let warning = fitWarning(aspect: Double(aspect))
        let layout = verticalSize == .compact ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        layout {
            CreatorPreview(design: design, seconds: seconds, animated: true, aspect: aspect)
                .frame(maxWidth: 384, maxHeight: 220)
                .clipShape(.rect(cornerRadius: 6))
                .padding(.horizontal, 12)
            controls(warning: warning)
        }
        .background(Color(red: 0.106, green: 0.118, blue: 0.149))
        .navigationTitle(design.preset.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") { add() }
                    .accessibilityLabel("Add template")
                    .disabled(!model.isOpen || model.isImporting || warning != nil)
            }
        }
        .alert("Couldn’t add the template here.", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        }
    }

    private func fitWarning(aspect: Double) -> String? {
        // Check the actual font before adding. Wide letters can spill outside a badge even in a short label.
        let widths = [284.0, 284.0, 150.0]
        let unit = min(0.76 * aspect / 600, 0.23 / 102)
        for (index, layer) in design.layers(aspect: aspect).enumerated() {
            let text = layer.title.text
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "Enter text for " + design.preset.labels[index].lowercased() + "."
            }
            let font = UIFont(name: layer.title.fontName, size: 100) ?? UIFont.boldSystemFont(ofSize: 100)
            let width = (text as NSString).size(withAttributes: [.font: font]).width
            if Double(width) * layer.title.size / 100 > widths[index] * unit {
                return "Shorten the " + design.preset.labels[index].lowercased() + " text or choose a narrower font."
            }
        }
        return nil
    }

    private func controls(warning: String?) -> some View {
        let labels = design.preset.labels
        let panel = Color(red: 0.137, green: 0.153, blue: 0.196)
        return Form {
            Section {
                field(labels[0], $design.name, "creator.name")
                field(labels[1], $design.detail, "creator.detail")
                field(labels[2], $design.action, "creator.action")
                if let warning { Text(warning).font(.footnote).foregroundStyle(.orange) }
                ColorPicker("Accent colour", selection: accent, supportsOpacity: false)
                Picker("Font", selection: $design.fontName) {
                    ForEach(TitleFont.choices) { font in
                        Text(font.name).font(.custom(font.postScriptName, size: 16)).tag(font.postScriptName)
                    }
                }
            }
            .listRowBackground(panel)
            Section("At the playhead") {
                Stepper("Duration · \(seconds) s", value: $seconds, in: 2...20)
                Toggle("Keep together as one clip", isOn: $nest)
            }
            .listRowBackground(panel)
        }
        .font(.subheadline)
        .environment(\.defaultMinListRowHeight, 44)
        .listSectionSpacing(.compact)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    private func field(_ label: String, _ value: Binding<String>, _ id: String) -> some View {
        LabeledContent(label) {
            TextField(label, text: value)
                .autocorrectionDisabled()
                .multilineTextAlignment(.trailing)
                .frame(minHeight: 44)
                .accessibilityLabel(label)
                .accessibilityIdentifier(id)
        }
    }

    private var accent: Binding<Color> {
        Binding(get: { design.accent.captionColor }, set: { color in
            let value = color.resolve(in: EnvironmentValues())
            design.accent = RGBA(Double(value.red), Double(value.green), Double(value.blue))
        })
    }

    private func add() {
        let time = model.player.time
        var clip: UUID?
        let added = model.edit("Add \(design.preset.title)") { project in
            clip = try design.insert(into: &project, at: time, seconds: seconds, nest: nest)
        }
        guard added, let clip else { failed = true; return }
        model.selection = clip
        close()
    }
}
