import EditorCore
import SwiftUI

struct AutoCensorPanel: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var store: TranscriptStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    private enum Words { case extra, allowed }
    @FocusState private var editing: Words?
    @State private var extra = ""
    @State private var allowed = ""
    @State private var selectedOnly = false
    @State private var filter = ProfanityFilter.mask
    @State private var pitch = 880.0
    @State private var level = 0.2
    @State private var reviewedRevisions: [UUID: MediaFileIdentity]?
    @State private var review: Input?
    @State private var results = CensorReview()
    @State private var custom: [String: UUID] = [:]
    @State private var choices: [String: WordCensor.Sound] = [:]
    @State private var removing: Set<PreviousCensor> = []
    @State private var preview: Task<Void, Never>?
    @State private var error: String?
    @State private var blur = false
    @State private var applying: Task<Void, Never>?

    private struct Input: Equatable, Sendable {
        let project: Project
        let files: [UUID: Transcript]
        let sourceStreams: [UUID: [Int]]
        let rules: CaptionCleanup
    }

    private var selected: UUID? {
        model.selection.flatMap { model.soundClip(of: $0)?.id }
    }

    private var input: Input {
        func list(_ text: String) -> [String] {
            text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        let rules = CaptionCleanup(profanity: filter, extraProfanity: list(extra), allowedWords: list(allowed))
        return Input(project: model.project, files: store.all, sourceStreams: store.confirmedMicrophones,
                     rules: rules)
    }

    var body: some View {
        let request = input
        let scope = selectedOnly ? selected : nil
        let visible = results.scoped(to: scope)
        let changes = scope == nil ? choices : visible.actions(choices)
        let removals = removing.intersection(visible.previous)
        VStack(spacing: 0) {
            HStack {
                Button {
                    if applying != nil {
                        applying?.cancel()
                        model.cancelAnalysis()
                    } else { dismiss() }
                } label: {
                    Text(applying == nil ? "Close" : "Cancel").frame(minWidth: 46, minHeight: 46)
                }
                .accessibilityIdentifier("censor.close")
                Spacer(minLength: 0)
                if editing != nil {
                    Button { editing = nil } label: {
                        Image(systemName: "keyboard.chevron.compact.down").frame(width: 46, height: 46)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Hide keyboard")
                    .accessibilityIdentifier("censor.hideKeyboard")
                } else {
                    Text("Auto censor").font(.headline).lineLimit(1).minimumScaleFactor(0.65)
                }
                Spacer(minLength: 0)
                Button {
                    editing = nil
                    model.player.pause()
                    applying = Task { @MainActor in
                        defer { applying = nil }
                        if await model.autoCensor(changes, cleanup: request.rules, pitch: pitch, level: level,
                                                  blur: blur, custom: custom, removing: removals,
                                                  reviewed: request.project, reviewedFiles: request.files,
                                                  sourceStreams: request.sourceStreams,
                                                  reviewedRevisions: reviewedRevisions ?? [:]) {
                            dismiss()
                        } else if !Task.isCancelled {
                            error = model.message ?? "Couldn’t apply these changes."
                            model.message = nil
                        }
                    }
                } label: {
                    Text("Apply").frame(minWidth: 46, minHeight: 46)
                }
                .disabled(applying != nil || review != request || (changes.isEmpty && removals.isEmpty) || (selectedOnly && selected == nil))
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
                    if review == request, !visible.gaps.isEmpty {
                        Text("Some speech may be unfiltered. Check the marked times, mute as needed and review the captions.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    TextField("Also censor, comma separated", text: $extra)
                        .focused($editing, equals: .extra)
                        .accessibilityIdentifier("censor.include")
                        .frame(minHeight: 46)
                    TextField("Allow, comma separated", text: $allowed)
                        .focused($editing, equals: .allowed)
                        .frame(minHeight: 46)
                    Picker("Timed captions", selection: $filter) {
                        ForEach(ProfanityFilter.allCases) { mode in Text(mode.title).tag(mode) }
                    }.frame(minHeight: 44)
                    Toggle("Blur mouth · single face", isOn: $blur).frame(minHeight: 44)
                    if blur {
                        Text("Slow motion uses frame sampling while the blur is active. Effects like Mirror can blur a second area. Check each frame before sharing.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    DisclosureGroup("Pitch and level") {
                        Text("\(Int(pitch)) Hz")
                        Slider(value: $pitch, in: 100...4000, step: 10).accessibilityLabel("Pitch")
                        Text("Level \(Int(level * 100))%")
                        Slider(value: $level, in: 0...1).accessibilityLabel("Level")
                    }.frame(minHeight: 44)
                    Text("Only transcribed audio is checked. Multi-track files use the microphones you chose for transcription. Automatic checks likely voice tracks and skips unknown layouts. Listen to all tracks before sharing.")
                        .font(.caption).foregroundStyle(.secondary)
                    if changes.values.contains(.custom) || changes.values.contains(.reverse) {
                        Text("Short mono samples are saved in the project. Reversed speech can be recovered. On a reversed clip, Reverse plays the word forwards. Choose Mute or Bleep to hide it.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if request.project.tracks.contains(where: { $0.clips.contains { $0.isEnabled && $0.censors != nil } }) {
                        Text("Existing edits stay in place. Skip keeps the current sound. Review corrected timings before sharing.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let error { Text(error).foregroundStyle(.orange) }
                    if review != request {
                        ProgressView()
                    } else {
                        ForEach(visible.gaps.indices, id: \.self) { i in
                            let gap = visible.gaps[i]
                            Text("Check \(gap.track) · \(gap.start.seconds, specifier: "%.3f")–\(gap.end.seconds, specifier: "%.3f") s")
                                .font(.caption.monospacedDigit()).foregroundStyle(.orange)
                        }
                        if !visible.previous.isEmpty {
                            Text("Previous audio edits").font(.headline)
                            Text("These no longer match the word list or timing. Removing an edit can reveal speech. Captions and blur stay in place.")
                                .font(.caption).foregroundStyle(.secondary)
                            ForEach(visible.previous, id: \.self) { edit in removal(edit) }
                            Divider()
                        }
                        if visible.hits.isEmpty && visible.gaps.isEmpty {
                            Text(store.all.isEmpty ? "Transcribe the timeline first." : "No matching words on eligible tracks.")
                        }
                        if visible.hits.contains(where: { visible.labels[$0.id] != nil }) {
                            Text(selectedOnly ? "Only this clip’s audio is selected. Check Sequence for other parts."
                                              : "A cut can split a word. Review each part separately.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(visible.hits) { hit in row(hit, part: visible.labels[hit.id]) }
                    }
                }
            }
            .autocorrectionDisabled()
            .submitLabel(.done)
            .onSubmit { editing = nil }
            .scrollDismissesKeyboard(.interactively)
            .disabled(applying != nil)
        }
        .interactiveDismissDisabled(applying != nil)
        .font(.subheadline)
        .padding(.horizontal, 14)
        .frame(idealWidth: 328, maxWidth: 480, idealHeight: 440)
        .presentationCompactAdaptation(.sheet)
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(440), .large])
        .onChange(of: scope) { _, _ in removing = [] }
        .task(id: request) {
            if reviewedRevisions == nil { reviewedRevisions = model.censorReviewRevisions() }
            error = nil
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            let updated = await Task.detached {
                var result = CensorReview(
                    hits: request.project.censorHits(request.files, cleanup: request.rules, sourceStreams: request.sourceStreams),
                    previous: request.project.previousCensors(request.files, cleanup: request.rules,
                                                              sourceStreams: request.sourceStreams))
                result.checkCoverage(in: request.project, files: request.files, rules: request.rules,
                                     sourceStreams: request.sourceStreams)
                return result
            }.value
            guard !Task.isCancelled else { return }
            // Preserve explicit skips and mutes when the user adjusts word lists or caption settings.
            let prior = Dictionary(uniqueKeysWithValues: results.hits.map { ($0.id, $0) })
            removing = []
            var next: [String: WordCensor.Sound] = [:]
            for hit in updated.hits {
                // Keep past decisions unless the user deliberately chooses a replacement.
                if let old = prior[hit.id], old.text == hit.text, old.range == hit.range, old.mediaID == hit.mediaID,
                   let review, let before = review.project.clip(old.clipID), let after = request.project.clip(hit.clipID),
                   before.reversed == after.reversed,
                   review.project.censorStreams(before, sourceStreams: review.sourceStreams)
                    == request.project.censorStreams(after, sourceStreams: request.sourceStreams) {
                    // Speaker names and IDs can change without altering a reviewed word.
                    next[hit.id] = choices[hit.id]
                } else if !alreadyApplied(hit, in: request) {
                    let wasMuted = updated.previous.contains {
                        $0.clipID == hit.clipID && $0.sound == .mute && $0.timeline.overlaps(hit.range)
                    }
                    next[hit.id] = wasMuted ? .mute : .bleep
                }
            }
            results = updated
            choices = next
            review = request
        }
        .onDisappear {
            applying?.cancel()
            preview?.cancel()
            model.player.pause()
        }
    }

    private func removal(_ edit: PreviousCensor) -> some View {
        Toggle(isOn: Binding(get: { removing.contains(edit) }, set: { remove in
            if remove { removing.insert(edit) } else { removing.remove(edit) }
        })) {
            VStack(alignment: .leading) {
                Text("Remove \(edit.sound.rawValue)")
                if let at = model.project.locate(edit.clipID) {
                    let track = model.project.tracks[at.track]
                    let media = model.project.mediaItem(track.clips[at.clip].mediaID)
                    Text([track.name, media?.name].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).lineLimit(2)
                }
                Text("\(edit.timeline.start.seconds, specifier: "%.2f") s · Stream \(edit.stream + 1)")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.frame(minHeight: 44)
    }

    private func alreadyApplied(_ hit: TimelineWord, in request: Input) -> Bool {
        guard let source = request.files[hit.mediaID]?.words[hit.index].range,
              let clip = request.project.clip(hit.clipID) else { return false }
        return request.project.censorStreams(clip, sourceStreams: request.sourceStreams).allSatisfy { stream in
            clip.censors?.contains(where: { $0.stream == stream && $0.source == source }) == true
        }
    }

    private func treatment(_ hit: TimelineWord) -> String {
        if choices[hit.id] == .custom, let id = custom[hit.id] {
            return model.project.mediaItem(id)?.name ?? "Missing sound"
        }
        return choices[hit.id]?.rawValue.capitalized ?? "Skip"
    }

    private func row(_ hit: TimelineWord, part: String?) -> some View {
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
            }.accessibilityLabel(["Play \(hit.text)", part].compactMap { $0 }.joined(separator: ", "))
            VStack(alignment: .leading) {
                Text(hit.text)
                if let part { Text(part).font(.caption).foregroundStyle(.secondary) }
                Text("\(hit.start.seconds, specifier: "%.2f") s").monospacedDigit().foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                Button("Bleep") { choices[hit.id] = .bleep }
                Button("Mute") { choices[hit.id] = .mute }
                if model.project.clip(hit.clipID)?.reversed == true {
                    Button("Reverse (plays forwards)") { choices[hit.id] = .reverse }
                } else {
                    Button("Reverse") { choices[hit.id] = .reverse }
                }
                Menu("Project sound") {
                    let sounds = model.project.media.filter { $0.kind == .audio }
                    if sounds.isEmpty { Text("Import a sound first") }
                    ForEach(sounds) { item in
                        Button(item.name) {
                            custom[hit.id] = item.id
                            choices[hit.id] = .custom
                        }
                    }
                }
                Button("Skip") { choices[hit.id] = nil }
            } label: {
                Text(treatment(hit)).lineLimit(1).frame(minWidth: 44, maxWidth: 112, minHeight: 44, alignment: .trailing)
            }.accessibilityLabel(["Treatment for \(hit.text)", part].compactMap { $0 }.joined(separator: ", "))
                .accessibilityValue(treatment(hit))
        }
    }
}
