import EditorCore
import SwiftUI

struct AutoCensorPanel: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var store: TranscriptStore
    @Environment(\.dismiss) private var dismiss
    @State private var extra = ""
    @State private var allowed = ""
    @State private var selectedOnly = false
    @State private var filter = ProfanityFilter.mask
    @State private var pitch = 880.0
    @State private var level = 0.2
    @State private var review: Input?
    @State private var hits: [TimelineWord] = []
    @State private var choices: [String: WordCensor.Sound] = [:]
    @State private var preview: Task<Void, Never>?
    @State private var error: String?
    @State private var blur = false
    @State private var applying: Task<Void, Never>?

    private struct Input: Equatable, Sendable {
        let project: Project
        let files: [UUID: Transcript]
        let rules: CaptionCleanup
        let clipID: UUID?
    }

    private var selected: UUID? {
        model.selection.flatMap { model.soundClip(of: $0)?.id }
    }

    private var input: Input {
        func list(_ text: String) -> [String] {
            text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        let rules = CaptionCleanup(profanity: filter, extraProfanity: list(extra), allowedWords: list(allowed))
        return Input(project: model.project, files: store.all, rules: rules, clipID: selectedOnly ? selected : nil)
    }

    var body: some View {
        let request = input
        VStack(spacing: 0) {
            HStack {
                Button(applying == nil ? "Close" : "Cancel") {
                    if applying != nil {
                        applying?.cancel()
                        model.cancelAnalysis()
                    } else { dismiss() }
                }.accessibilityIdentifier("censor.close")
                Spacer()
                Text("Auto censor").font(.headline)
                Spacer()
                Button("Apply") {
                    model.player.pause()
                    applying = Task { @MainActor in
                        defer { applying = nil }
                        if await model.autoCensor(choices, cleanup: request.rules, pitch: pitch, level: level, blur: blur) {
                            dismiss()
                        } else if !Task.isCancelled {
                            error = model.message ?? "Couldn’t apply these changes."
                            model.message = nil
                        }
                    }
                }
                .disabled(applying != nil || review != request || choices.isEmpty || (selectedOnly && selected == nil))
            }.frame(minHeight: 44)
            Divider()
            if applying != nil { ProgressView("Applying changes…") }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if selected != nil {
                        Picker("Scope", selection: $selectedOnly) {
                            Text("Sequence").tag(false)
                            Text("Selected clip").tag(true)
                        }.pickerStyle(.segmented).frame(minHeight: 44)
                    }
                    TextField("Also censor, comma separated", text: $extra).frame(minHeight: 44)
                    TextField("Allow, comma separated", text: $allowed).frame(minHeight: 44)
                    Picker("Timed captions", selection: $filter) {
                        ForEach(ProfanityFilter.allCases) { mode in Text(mode.title).tag(mode) }
                    }.frame(minHeight: 44)
                    Toggle("Blur mouth · single face", isOn: $blur).frame(minHeight: 44)
                    DisclosureGroup("Bleep settings") {
                        Text("\(Int(pitch)) Hz")
                        Slider(value: $pitch, in: 100...4000, step: 10).accessibilityLabel("Pitch")
                        Text("Level \(Int(level * 100))%")
                        Slider(value: $level, in: 0...1).accessibilityLabel("Level")
                    }.frame(minHeight: 44)
                    Text("Only transcribed audio is checked. Multi-track files use likely voice tracks and skip unknown layouts. Verify the result before sharing.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let error { Text(error).foregroundStyle(.orange) }
                    if review != request {
                        ProgressView()
                    } else if hits.isEmpty {
                        Text(store.all.isEmpty ? "Transcribe the timeline first." : "No matching words on eligible tracks.")
                    } else {
                        ForEach(hits) { hit in row(hit) }
                    }
                }
            }.disabled(applying != nil)
        }
        .interactiveDismissDisabled(applying != nil)
        .font(.subheadline)
        .padding(.horizontal, 14)
        .frame(width: 312, height: 440)
        .task(id: request) {
            error = nil
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            let matches = await Task.detached {
                request.project.censorHits(request.files, cleanup: request.rules, clipID: request.clipID)
            }.value
            guard !Task.isCancelled else { return }
            // Preserve explicit skips and mutes when the user adjusts word lists or caption settings.
            let prior = Set(hits)
            var next: [String: WordCensor.Sound] = [:]
            for hit in matches {
                next[hit.id] = prior.contains(hit) ? choices[hit.id] : .bleep
            }
            hits = matches
            choices = next
            review = request
        }
        .onDisappear {
            applying?.cancel()
            preview?.cancel()
            model.player.pause()
        }
    }

    private func row(_ hit: TimelineWord) -> some View {
        HStack {
            Button {
                preview?.cancel()
                model.player.pause()
                model.player.seek(to: hit.start)
                model.player.play()
                preview = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(hit.range.duration.seconds + 0.15))
                    if !Task.isCancelled { model.player.pause() }
                }
            } label: {
                Image(systemName: "play.fill").frame(width: 44, height: 44)
            }.accessibilityLabel("Play \(hit.text)")
            VStack(alignment: .leading) {
                Text(hit.text)
                Text("\(hit.start.seconds, specifier: "%.2f") s").monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer()
            Picker("Treatment for \(hit.text)", selection: $choices[hit.id]) {
                Text("Bleep").tag(Optional(WordCensor.Sound.bleep))
                Text("Mute").tag(Optional(WordCensor.Sound.mute))
                Text("Skip").tag(nil as WordCensor.Sound?)
            }.labelsHidden().frame(minHeight: 44)
        }
    }
}
