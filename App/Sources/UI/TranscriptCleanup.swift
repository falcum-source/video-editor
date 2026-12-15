import EditorCore
import SwiftUI

struct TranscriptCleanup: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var settings: FillerSettings
    @State private var adding = false
    @State private var phrase = ""
    @State private var loading = false
    @State private var preview: Preview?
    @State private var selected: Set<String> = []
    @State private var error: String?

    private let sky = Color(red: 0.49, green: 0.75, blue: 1)
    private let card = Color(red: 0.137, green: 0.153, blue: 0.196)

    init(model: EditorModel, language: String) {
        self.model = model
        var defaults = FillerSettings(language: language)
        if defaults.fillers[language] == nil { defaults.fillers[language] = [] }
        _settings = State(initialValue: defaults)
    }

    var body: some View {
        NavigationStack {
            Group {
                if loading {
                    ProgressView("Checking speech and pauses…").task { await findCuts() }
                } else if let preview {
                    review(preview)
                } else {
                    options
                }
            }
            .navigationTitle("Fillers and pauses")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                if preview != nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Edit settings") {
                            preview = nil
                            error = nil
                        }
                    }
                }
            }
        }
        .tint(sky)
    }

    private var phrases: [String] { settings.fillers[settings.language] ?? [] }

    private var canAdd: Bool {
        let tokens = TranscriptSearch.tokens(phrase)
        return !tokens.isEmpty && !settings.phrases.contains(tokens)
    }

    private var options: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Filler words", isOn: $settings.removeFillers).frame(minHeight: 44)
                if settings.removeFillers {
                    Picker("Filler language", selection: $settings.language) {
                        ForEach(settings.fillers.keys.sorted(), id: \.self) { code in
                            Text(Locale.current.localizedString(forLanguageCode: code) ?? code).tag(code)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(minHeight: 44)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 5)], spacing: 5) {
                        ForEach(phrases, id: \.self) { word in
                            Button {
                                let key = settings.language
                                settings.fillers[key]?.removeAll { $0 == word }
                            } label: {
                                Label(word, systemImage: "xmark")
                                    .padding(.horizontal, 4)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .background(card, in: .rect(cornerRadius: 5))
                            }
                            .accessibilityLabel("Remove \(word) from filler list")
                        }
                        Button {
                            phrase = ""
                            adding = true
                        } label: {
                            Label("Add", systemImage: "plus")
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(sky.opacity(0.15), in: .rect(cornerRadius: 5))
                        }
                        .accessibilityLabel("Add phrase")
                    }
                    .font(.caption.weight(.medium))
                    .alert("Add phrase", isPresented: $adding) {
                        TextField("Word or phrase", text: $phrase)
                        Button("Cancel", role: .cancel) {}
                        Button("Add") {
                            let key = settings.language
                            settings.fillers[key, default: []].append(phrase.trimmingCharacters(in: .whitespacesAndNewlines))
                        }
                        .disabled(!canAdd)
                    }
                }
                Divider()
                Toggle("Shorten pauses", isOn: $settings.removePauses).frame(minHeight: 44)
                if settings.removePauses {
                    LabeledContent("Minimum pause") {
                        Text("\(settings.minPause.seconds, specifier: "%.1f") s").monospacedDigit()
                    }
                    Slider(value: Binding(get: { settings.minPause.seconds },
                                          set: { settings.minPause = EditorCore.Time(seconds: $0) }),
                           in: 0.3...3, step: 0.1)
                        .accessibilityLabel("Minimum pause")
                        .accessibilityValue(Text("\(settings.minPause.seconds, specifier: "%.1f") seconds"))
                        .frame(minHeight: 44)
                    Text("Each pause keeps about a quarter of a second.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Text("Filler words are matched in transcribed clips only.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding()
        }
        .safeAreaInset(edge: .bottom) {
            action("Preview cuts", enabled: settings.removePauses || (settings.removeFillers && !phrases.isEmpty)) {
                error = nil
                loading = true
            }
        }
    }

    private func review(_ result: Preview) -> some View {
        let rate = result.project.settings.frameRate
        let cuts = result.cuts
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 5) {
                if cuts.isEmpty {
                    ContentUnavailableView("No matches", systemImage: "waveform",
                                           description: Text("Check the transcript or adjust your settings."))
                } else {
                    Text("Selected sections will be removed across unlocked tracks. Gaps will close in one undoable edit.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if result.reviewPauses {
                        Text("Some clips have no transcript words. Check each pause before selecting it.")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    Button(selected.isEmpty ? "Select all" : "Clear selection") {
                        selected = selected.isEmpty ? Set(cuts.map(\.id)) : []
                    }
                    .frame(minHeight: 44)
                    ForEach(cuts) { cut in
                        let checked = selected.contains(cut.id)
                        Button {
                            if checked { selected.remove(cut.id) } else { selected.insert(cut.id) }
                        } label: {
                            HStack {
                                Image(systemName: checked ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(sky)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(cut.reason == .pause ? "Pause" : cut.text)
                                    Text("\(rate.timecode(cut.range.start)) – \(rate.timecode(cut.range.end))")
                                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .background(checked ? sky.opacity(0.16) : card, in: .rect(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(checked ? .isSelected : [])
                    }
                }
            }
            .padding()
        }
        .safeAreaInset(edge: .bottom) {
            action("Remove \(selected.count)", enabled: !selected.isEmpty) {
                guard validate(result) else { return }
                if model.removeFillers(cuts.filter { selected.contains($0.id) }) {
                    dismiss()
                } else {
                    error = model.message ?? "Couldn’t remove these sections."
                    model.message = nil
                }
            }
        }
    }

    private func action(_ title: String, enabled: Bool, perform: @escaping () -> Void) -> some View {
        VStack {
            if let error { Text(error).font(.footnote).foregroundStyle(.orange) }
            Button(action: perform) {
                Text(title).font(.subheadline.bold()).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(sky.opacity(0.25), in: .rect(cornerRadius: 5))
            }
            .disabled(!enabled).opacity(enabled ? 1 : 0.45)
        }
        .padding(.horizontal).padding(.vertical, 8)
        .background(.bar)
    }

    // A cut belongs to the exact timeline and words that produced it, even with another window open.
    private struct Preview {
        let project: Project
        let path: [UUID]
        let words: [UUID: Transcript]
        var cuts: [TranscriptCut] = []
        var reviewPauses = false
    }

    @MainActor
    private func findCuts() async {
        var result = Preview(project: model.project, path: model.timelinePath, words: model.transcripts.all)
        result.cuts = await model.fillerPreview(settings: settings)
        guard !Task.isCancelled else { return }
        loading = false
        guard validate(result) else { return }
        result.reviewPauses = result.cuts.contains { $0.reason == .pause }
            && result.project.transcribedClips().contains { result.words[$0.clip.mediaID]?.words.isEmpty != false }
        selected = Set(result.cuts.filter { !result.reviewPauses || $0.reason == .filler }.map(\.id))
        preview = result
    }

    private func validate(_ result: Preview) -> Bool {
        guard model.isOpen, !model.isDragging, model.timelinePath == result.path,
              model.project == result.project, model.transcripts.all == result.words else {
            preview = nil
            error = "The timeline or transcript changed. Preview the cuts again."
            return false
        }
        return true
    }
}
