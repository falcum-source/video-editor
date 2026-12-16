import EditorCore
import SwiftUI

struct DialogueSpeakerDraft: Identifiable {
    let voice: DialogueSpeakers.Voice
    let list: DialogueSpeakers
    let fallback: String
    var id: Int { voice.id }
}

struct DialogueSpeakerEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    let draft: DialogueSpeakerDraft
    let save: (String, RGBA?) -> Bool
    @State private var name: String
    @State private var chosen: RGBA?
    @State private var failed = false
    @FocusState private var typing: Bool
    private static let labels = ["Red", "Cyan", "Yellow", "Green", "Purple", "Orange"]

    init(draft: DialogueSpeakerDraft, save: @escaping (String, RGBA?) -> Bool) {
        self.draft = draft
        self.save = save
        _name = State(initialValue: draft.list.aliases.values[draft.id] ?? "")
    }

    static func colorName(_ color: RGBA) -> String {
        if color == .white { return "White" }
        if let i = GameDialogue.palette.firstIndex(of: color), labels.indices.contains(i) { return labels[i] }
        let components = [color.red, color.green, color.blue].map {
            String(format: "%02X", Int((min(max($0.isFinite ? $0 : 0, 0), 1) * 255).rounded()))
        }
        return "#" + components.joined()
    }

    private var clean: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool { clean.isEmpty || DialogueSpeakerNames.valid(clean) }
    private var changed: Bool {
        clean != (draft.list.aliases.values[draft.id] ?? "") || (chosen != nil && chosen != draft.voice.color)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(draft.list.scope.track.name).font(.headline)
                    Text("Speaker name").font(.subheadline.bold())
                    TextField(draft.fallback, text: $name)
                        .focused($typing).submitLabel(.done).onSubmit { typing = false }
                        .autocorrectionDisabled().textInputAutocapitalization(.words)
                        .padding(.horizontal, 12).frame(minHeight: 46)
                        .background(Color.white.opacity(0.08))
                        .accessibilityLabel("Name on this caption track")
                        .accessibilityIdentifier("caption.speakers.name")
                    if !valid {
                        Text("Use a shorter, single-line name.").foregroundStyle(.orange).font(.footnote)
                    }
                    Text("Leave blank for “\(draft.fallback)”. Names stay on this device and appear in WebVTT when speaker names are on.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if let example = draft.voice.example {
                        colorControls(example)
                    } else {
                        Text("This speaker only shares lines. Each line uses the colour of the person with the most words.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(16).frame(maxWidth: 480)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(red: 0.106, green: 0.118, blue: 0.149))
            .navigationTitle("Speaker \(draft.id + 1)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.frame(minHeight: 46)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if save(clean, chosen) { dismiss() } else { failed = true }
                    }
                    .frame(minHeight: 46)
                    .disabled(!valid || !changed)
                    .accessibilityIdentifier("caption.speakers.save")
                }
            }
        }
        .preferredColorScheme(.dark)
        .alert("Couldn’t save this speaker", isPresented: $failed) {
            Button("Close") { dismiss() }
        } message: {
            Text("No changes were made. Check the track and available storage, then reopen the speaker list.")
        }
    }

    private func colorControls(_ example: TitleContent) -> some View {
        let color = chosen ?? draft.voice.color
        let fallback = DialogueSpeakers.defaultColor(draft.id, for: example)
        var sample = example
        if let color { DialogueSpeakers.apply(color, to: &sample) }
        return VStack(alignment: .leading, spacing: 10) {
            CaptionSample(look: sample, animate: false)
            Text(color.map(Self.colorName) ?? "Mixed colours").font(.subheadline.bold())
            let columns = Array(repeating: GridItem(.flexible(minimum: 46), spacing: 6),
                                count: typeSize.isAccessibilitySize ? 2 : 3)
            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(GameDialogue.palette.indices, id: \.self) { i in
                    let swatch = GameDialogue.palette[i]
                    let active = color == swatch
                    Button { chosen = swatch } label: {
                        VStack(spacing: 5) {
                            Circle().fill(swatch.captionColor).frame(width: 20, height: 20)
                                .overlay {
                                    if active {
                                        Image(systemName: "checkmark").font(.system(size: 12, weight: .black))
                                            .foregroundStyle(i == 0 ? Color.white : Color.black)
                                    }
                                }
                            Text(Self.colorName(swatch)).font(.caption.weight(.medium))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(6).frame(maxWidth: .infinity, minHeight: 54)
                        .background(Color.white.opacity(active ? 0.13 : 0.05))
                        .overlay { if active { Rectangle().strokeBorder(Color.accentColor, lineWidth: 2) } }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Self.colorName(swatch))
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .accessibilityIdentifier("caption.speakers.color.\(i)")
                }
            }
            ColorPicker("Custom colour", selection: Binding(
                get: { (color ?? fallback).captionColor },
                set: { value in
                    let c = value.resolve(in: EnvironmentValues())
                    func component(_ x: Float) -> Double { Double(min(1, max(0, x))) }
                    chosen = RGBA(component(c.red), component(c.green), component(c.blue))
                }
            ), supportsOpacity: false)
            .frame(minHeight: 46)
            Button("Restore default colour") { chosen = fallback }
                .frame(minHeight: 46)
                .disabled(color == fallback)
            let count = draft.voice.count
            let lines = count == 1 ? "1 caption" : "\(count) captions"
            Text("Colour applies to \(lines) on this track. Game dialogue keeps white letters. Undo restores the previous colours. Names are saved separately.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}
