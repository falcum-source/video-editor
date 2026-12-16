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
    @State private var decisions = CensorReview.Decisions()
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
        let missingSelection = selectedOnly && scope == nil
        let visible = missingSelection ? CensorReview() : results.scoped(to: scope)
        let pending = visible.needsDecision(decisions)
        let changes = selectedOnly ? visible.actions(decisions.choices) : decisions.choices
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
                .disabled(applying != nil || review != request || (changes.isEmpty && removals.isEmpty) || missingSelection || pending)
            }.frame(minHeight: 44)
            Divider()
            if applying != nil { ProgressView("Applying changes…") }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if selected != nil || selectedOnly {
                        Picker("Scope", selection: $selectedOnly) {
                            Text("Sequence").tag(false)
                            Text("Selected clip").tag(true)
                        }.pickerStyle(.segmented).frame(minHeight: 44)
                    }
                    if missingSelection {
                        Text("The selected clip is unavailable. Switch to Sequence to review all clips.")
                            .font(.caption).foregroundStyle(.orange)
                    } else if review == request, pending {
                        Text("Some streams already have edits. Choose a treatment or keep the edits for each marked word.")
                            .font(.caption).foregroundStyle(.orange)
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
                    Text("Play checks the current mix. Review uses the transcribed microphones. Automatic checks likely voice tracks and skips unknown layouts. Listen to all tracks before sharing.")
                        .font(.caption).foregroundStyle(.secondary)
                    if changes.values.contains(.custom) || changes.values.contains(.reverse) ||
                        visible.previous.contains(where: { $0.sound == .reverse }) ||
                        visible.hits.contains(where: { hit in
                            visible.routes[hit.id]?.edits.contains { $0.sound == .reverse } == true
                        }) {
                        Text("Short sound samples are saved in the project. Reverse is recoverable. Changing clip direction later leaves the saved word as it was.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if request.project.tracks.contains(where: { $0.clips.contains { $0.isEnabled && $0.censors != nil } }) {
                        Text("Keep and Skip leave the sound as it is. To update matching captions or blur, choose a treatment again.")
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
                        if !missingSelection && visible.hits.isEmpty && visible.gaps.isEmpty {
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
            .accessibilityIdentifier("censor.review")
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
            removing = []
            let next = updated.refreshed(from: results, keeping: decisions)
            custom = custom.filter { next.choices[$0.key] == .custom }
            results = updated
            decisions = next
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

    private func treatment(_ hit: TimelineWord) -> String {
        if decisions.undecided.contains(hit.id) { return "Choose" }
        if decisions.choices[hit.id] == .custom, let id = custom[hit.id] {
            return model.project.mediaItem(id)?.name ?? "Missing sound"
        }
        if let sound = decisions.choices[hit.id] { return sound.rawValue.capitalized }
        return results.routes[hit.id]?.existing == nil ? "Skip" : "Keep edits"
    }

    private func row(_ hit: TimelineWord, part: String?) -> some View {
        let route = results.routes[hit.id]
        let location = route?.label(part: part) ?? part
        let context = [location, String(format: "%.2f s", hit.start.seconds)].compactMap { $0 }.joined(separator: ", ")
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        return VStack(alignment: .leading, spacing: 2) {
            layout {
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
                }.accessibilityLabel("Play current mix for \(hit.text), \(context)")
                VStack(alignment: .leading) {
                    Text(hit.text)
                    if let location { Text(location).font(.caption).foregroundStyle(.secondary) }
                    if let route, let existing = route.existing, !route.partial {
                        Text("Current · \(existing)").font(.caption).foregroundStyle(.secondary)
                    }
                    Text("\(hit.start.seconds, specifier: "%.2f") s").monospacedDigit().foregroundStyle(.secondary)
                }
                if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                Menu {
                    Button("Bleep") { decisions.choose(.bleep, for: hit.id) }
                    Button("Mute") { decisions.choose(.mute, for: hit.id) }
                    if route?.reversed == true {
                        Button("Reverse (plays forwards)") { decisions.choose(.reverse, for: hit.id) }
                    } else {
                        Button("Reverse") { decisions.choose(.reverse, for: hit.id) }
                    }
                    Menu("Project sound") {
                        let sounds = model.project.media.filter { $0.kind == .audio }
                        if sounds.isEmpty { Text("Import a sound first") }
                        ForEach(sounds) { item in
                            Button(item.name) {
                                custom[hit.id] = item.id
                                decisions.choose(.custom, for: hit.id)
                            }
                        }
                    }
                    Button(route?.existing == nil ? "Skip" : "Keep existing edits") {
                        decisions.choose(nil, for: hit.id)
                    }
                } label: {
                    Text(treatment(hit)).lineLimit(2)
                        .frame(minWidth: 44, maxWidth: typeSize.isAccessibilitySize ? .infinity : 112,
                               minHeight: 44, alignment: typeSize.isAccessibilitySize ? .leading : .trailing)
                }.accessibilityLabel("Treatment for \(hit.text), \(context)")
                    .accessibilityValue(treatment(hit))
            }
            if decisions.choices[hit.id] == .reverse, route?.reversed == true {
                Text("This saves the word forwards. Choose Mute or Bleep to hide it.")
                    .font(.caption).foregroundStyle(.orange)
            } else if decisions.choices[hit.id] == nil, route?.edits.contains(where: { $0.sound == .reverse }) == true {
                Text(ReverseSpeech.notice).font(.caption).foregroundStyle(.orange)
            }
            if let warning = route?.warning {
                Text(warning).font(.caption).foregroundStyle(.orange)
            }
            Divider()
        }
    }
}
