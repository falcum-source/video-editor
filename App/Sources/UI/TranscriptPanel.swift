import EditorCore
import SwiftUI

struct TranscriptPanel: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var store: TranscriptStore
    @ObservedObject var progress: CaptionProgress
    @Environment(\.dismiss) private var dismiss
    @State private var source: UUID?
    @AppStorage(CaptionSpeechPrivacy.key) private var onDeviceOnly = CaptionSpeechPrivacy.initial
    @State private var language = Locale.current.identifier.replacingOccurrences(of: "_", with: "-")
    @State private var languages: [RecognitionLanguage] = []
    @State private var checkingLanguages = true
    @State private var refreshLanguages = UUID()
    @State private var cleanup = false
    @State private var censor = false
    @State private var changedCensoredAudio = false
    @State private var confirmReplacement: TranscriptRequest?
    @State private var quietReplacement: TranscriptReplacement?
    @State private var accepting: Task<Void, Never>?
    @State private var starting = false
    @State private var error: String?
    @State private var document: TranscriptDocument?
    @State private var documentInput: Input?
    @State private var selection: ClosedRange<Int>?
    @State private var query = ""
    @FocusState private var searching: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var jumpToFirstMatch = false
    @State private var matches: [ClosedRange<Int>] = []
    @State private var match = 0
    @State private var removal: TranscriptRemoval?
    @State private var correcting = false
    @State private var speaker: Int?
    @State private var renameScope: TranscriptDocument.Scope?
    @State private var replacement = ""
    @State private var speakerChange: SpeakerChange?
    @State private var naming: Naming?
    @State private var namingTask: Task<Void, Never>?
    @State private var reviewingSpeakers = false
    @State private var reviewFilter = TranscriptDocument.ReviewFilter.all
    @State private var savingSpeaker: Task<Void, Never>?
    @State private var showSavingSpeaker = false
    @State private var lastConfirmation: (token: TranscriptStore.Confirmation, run: ClosedRange<Int>, before: TranscriptDocument)?
    @State private var reviewSpeakers: [UUID: Set<Int>] = [:]
    @State private var resumeReview: (input: Input, selection: ClosedRange<Int>)?

    private struct Naming {
        let offer: IsolatedSpeaker
        let documentID: UUID
        let run: ClosedRange<Int>
        let detail: String
    }

    private struct SpeakerChange {
        let documentID: UUID
        let run: ClosedRange<Int>
        let index: Int?
        let newIn: Set<UUID>
        let name: String?
        let title: String
        let scope: TranscriptDocument.Scope
        let overlaps: Bool
        let recording: String?

        var asksForName: Bool { name == nil && !newIn.isEmpty }
    }

    private struct Input: Equatable {
        let project: Project
        let path: [UUID]
        let files: [UUID: Transcript]
        let inferred: [UUID: Set<Int>]
        let source: UUID?
    }

    private var input: Input {
        Input(project: model.project, path: model.timelinePath, files: store.all,
              inferred: store.inferredSpeakerWords, source: source)
    }
    private let sky = Color(red: 0.49, green: 0.75, blue: 1)
    private let card = Color(red: 0.137, green: 0.153, blue: 0.196)

    var body: some View {
        NavigationStack {
            GeometryReader { area in
                let layout = TranscriptPanelLayout(viewport: area.size, largeText: typeSize.isAccessibilitySize)
                ScrollView {
                    contents(layout)
                        .frame(maxWidth: .infinity, minHeight: area.size.height)
                }
                .scrollDismissesKeyboard(.interactively)
                .scrollBounceBehavior(.basedOnSize)
                .accessibilityIdentifier("transcript.panel")
            }
            .disabled((starting && !progress.isRunning) || savingSpeaker != nil)
            .overlay {
                if showSavingSpeaker && savingSpeaker != nil {
                    ProgressView("Saving speaker").padding().background(.regularMaterial, in: .rect(cornerRadius: 8))
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(red: 0.106, green: 0.118, blue: 0.149))
            .navigationTitle("Transcript")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { savingSpeaker?.cancel(); dismiss() }.disabled(starting || progress.isRunning)
                }
                if searching {
                    ToolbarItem(placement: .principal) {
                        Button { searching = false } label: {
                            Image(systemName: "keyboard.chevron.compact.down").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("Hide keyboard")
                        .accessibilityIdentifier("transcript.hideKeyboard")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        model.player.pause()
                        censor = true
                    } label: {
                        Image(systemName: "speaker.slash").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Auto censor")
                    .disabled(progress.isRunning || savingSpeaker != nil)
                    .popover(isPresented: $censor) {
                        AutoCensorPanel(model: model, store: store)
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        model.player.pause()
                        model.speakerAudition.stop()
                        cleanup = true
                    } label: {
                        Image(systemName: "scissors").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Remove fillers and pauses")
                    .disabled(progress.isRunning || savingSpeaker != nil || model.project.isEmpty)
                }
            }
        }
        .confirmationDialog("Replace this transcript and its corrections?", isPresented: Binding(
            get: { confirmReplacement != nil }, set: { if !$0 { confirmReplacement = nil } }
        ), titleVisibility: .visible, presenting: confirmReplacement) { request in
            Button("Transcribe again", role: .destructive) { transcribe(request) }
        } message: { _ in
            Text("This replaces the recording’s words, speaker assignments and names everywhere it appears. This cannot be undone.")
        }
        .alert("Some saved words may be missing", isPresented: Binding(
            get: { quietReplacement != nil }, set: { if !$0 { quietReplacement = nil } }
        ), presenting: quietReplacement) { replacement in
            Button("Keep saved transcript", role: .cancel) { replacement.discard() }
            Button("Replace anyway", role: .destructive) {
                accepting?.cancel()
                accepting = Task { @MainActor in
                    await model.acceptTranscriptReplacement(replacement)
                    if !Task.isCancelled { showError() }
                }
            }
        } message: { replacement in
            let at = model.project.settings.frameRate.timecode(replacement.missed)
            Text("The new transcript has a gap near \(at) where the saved one has words. Replacing it removes saved corrections, speaker assignments and names. This cannot be undone.")
        }
        .alert(speakerChange?.title ?? "Assign speaker", isPresented: Binding(
            get: { speakerChange != nil }, set: { if !$0 { speakerChange = nil } }
        ), presenting: speakerChange) { change in
            if change.asksForName {
                TextField("Speaker name", text: $replacement)
            }
            Button("Cancel", role: .cancel) {}
            Button(change.index == nil ? "Clear" : "Assign") { applySpeaker(change) }
                .disabled(change.asksForName && replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: { change in
            let warning = change.overlaps ? "Word times overlap. Check the selected words. " : ""
            let recording = change.recording.map { "“\($0)” · " } ?? ""
            Text(warning + recording + change.scope.summary + " Applies everywhere the source audio is used. This cannot be undone.")
        }
        .alert("Name Speaker \((naming?.offer.speaker ?? 0) + 1)", isPresented: Binding(
            get: { naming != nil }, set: { if !$0 { naming = nil } }
        ), presenting: naming) { request in
            TextField("Speaker name", text: $replacement)
            Button("Cancel", role: .cancel) {}
            Button("Save name") { saveName(request, name: replacement) }
                .disabled(replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: { request in
            Text(request.detail)
        }
        .interactiveDismissDisabled(starting || progress.isRunning)
        .tint(sky)
        .task(id: input) { await reload() }
        .task(id: savingSpeaker != nil) {
            showSavingSpeaker = false
            guard savingSpeaker != nil else { return }
            try? await Task.sleep(for: .milliseconds(180))
            if !Task.isCancelled { showSavingSpeaker = true }
        }
        .onChange(of: source) { _, _ in
            accepting?.cancel()
            quietReplacement?.discard()
            quietReplacement = nil
            error = nil
        }
        .onChange(of: store.all) { old, new in
            let changed = Set(new.keys.filter { id in
                guard let before = old[id]?.words, let after = new[id]?.words else { return false }
                return before.count != after.count || !zip(before, after).allSatisfy {
                    $0.text == $1.text && $0.range == $1.range
                }
            })
            if model.project.tracks.contains(where: { track in
                track.clips.contains { changed.contains($0.mediaID) && !($0.censors ?? []).isEmpty }
            }) { changedCensoredAudio = true }
        }
        .onChange(of: censor) { _, shown in
            if shown {
                model.speakerAudition.stop()
                changedCensoredAudio = false
            }
        }
        .sheet(item: $removal) { preview in
            TranscriptRemovalPanel(model: model, store: store, preview: preview)
                .presentationDetents([.height(430), .large])
                .presentationCornerRadius(18)
        }
        .sheet(isPresented: $cleanup) {
            let code = Locale(identifier: language).language.languageCode?.identifier ?? "en"
            TranscriptCleanup(model: model, language: code)
        }
        .onDisappear {
            model.speakerAudition.stop()
            namingTask?.cancel()
            savingSpeaker?.cancel()
            accepting?.cancel()
            quietReplacement?.discard()
            quietReplacement = nil
            model.player.pause()
        }
    }

    private func contents(_ layout: TranscriptPanelLayout) -> some View {
        VStack(spacing: 4) {
            if progress.isRunning {
                ProgressView("Transcribing speech…", value: progress.fraction)
                Button("Cancel transcription") { model.cancelTranscription() }.frame(minHeight: 44)
            } else {
                options
                if changedCensoredAudio {
                    Button("Transcript changed. Review censored audio") { censor = true }
                        .frame(minHeight: 44)
                }
                Divider()
                if let document, documentInput == input {
                    if document.words.isEmpty {
                        instructions
                    } else {
                        reader(document, layout: layout)
                    }
                } else {
                    ProgressView().frame(maxHeight: .infinity)
                }
                if let error { Text(error).font(.footnote).foregroundStyle(.orange) }
            }
        }
    }

    private var savedStreams: [Int] {
        source.flatMap { store.sourceStreams($0) } ?? []
    }

    private var localOnly: Bool { onDeviceOnly || !savedStreams.isEmpty }

    private var speechLanguage: RecognitionLanguage? {
        languages.first { $0.id == language }
    }

    private var languageProblem: String? {
        guard !checkingLanguages else { return nil }
        guard !languages.isEmpty else { return "No speech languages are available. Check the device’s language settings." }
        if localOnly && !languages.contains(where: { $0.onDevice }) {
            return savedStreams.isEmpty
                ? "No local languages available. Check language settings or turn off On-device only."
                : "This recording requires local recognition. Check language settings or edit the saved words."
        }
        guard let speechLanguage else { return "Choose the spoken language." }
        if localOnly && !speechLanguage.onDevice {
            return savedStreams.isEmpty
                ? "Choose a language marked On device or turn off On-device only."
                : "Choose a language marked On device to reuse the saved audio tracks."
        }
        return nil
    }

    private var optionLayout: AnyLayout {
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 6))
    }

    private var options: some View {
        let canListen = source != nil || !model.untranscribedMedia.isEmpty
        return VStack(spacing: 2) {
            optionLayout {
                Picker("Transcript source", selection: $source) {
                    Text("Timeline").tag(nil as UUID?)
                    ForEach(model.project.media.filter { $0.hasAudio && ($0.kind == .video || $0.kind == .audio) }) { item in
                        Text(item.name).tag(Optional(item.id))
                    }
                }
                .pickerStyle(.menu)
                .accessibilityLabel("Transcript source")
                .accessibilityIdentifier("Transcript source")
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                .background(card, in: .rect(cornerRadius: 5))
                if canListen {
                    let exists = source.flatMap { store.all[$0] } != nil
                    Button(exists ? "Retranscribe" : "Transcribe") {
                        guard !starting, !checkingLanguages, languageProblem == nil,
                              let locale = speechLanguage?.locale else { return }
                        model.speakerAudition.stop()
                        let request = model.transcriptRequest(source: source, locale: locale, localOnly: localOnly)
                        if request.replacesWords { confirmReplacement = request } else { transcribe(request) }
                    }
                    .padding(.horizontal, 8)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(sky.opacity(0.18), in: .rect(cornerRadius: 5))
                    .disabled(checkingLanguages || languageProblem != nil)
                }
            }
            .lineLimit(1)
            if canListen {
                speechOptions
                Text(privacyNotice)
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("transcript.privacy")
                if let languageProblem {
                    Text(languageProblem).font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.footnote.weight(.medium))
    }

    private var privacyNotice: String {
        if localOnly { return "Speech stays on this device." }
        return source == nil
            ? "Apple may process full source files on its servers, including trimmed portions and muted tracks."
            : "Apple may process the full recording on its servers, including parts outside the timeline."
    }

    private var speechOptions: some View {
        optionLayout {
            Menu {
                ForEach(languages) { option in
                    Button {
                        language = option.id
                    } label: {
                        let name = option.name + (option.onDevice ? " · On device" : " · Server")
                        if option.id == language { Label(name, systemImage: "checkmark") }
                        else { Text(name) }
                    }
                    .disabled(localOnly && !option.onDevice)
                }
                Button("Refresh languages", systemImage: "arrow.clockwise") {
                    checkingLanguages = true
                    refreshLanguages = UUID()
                }
            } label: {
                HStack(spacing: 4) {
                    Text(checkingLanguages ? "Checking…" : speechLanguage?.name ?? "Choose language")
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                }
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                .background(card, in: .rect(cornerRadius: 5))
            }
            .disabled(checkingLanguages)
            .accessibilityLabel("Speech language")
            .accessibilityValue(speechLanguage?.name ?? "Choose language")
            if savedStreams.isEmpty {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("On-device only")
                        Text("Shared with Auto captions")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .accessibilityHidden(true)
                    Toggle("On-device only", isOn: $onDeviceOnly)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityIdentifier("transcript.onDeviceOnly")
                        .accessibilityHint("Also changes Auto captions. When off, Apple may process speech on its servers.")
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Label("On-device only", systemImage: "lock.fill")
                    Text(savedStreams.count == 1 ? "Using saved audio track" : "Using \(savedStreams.count) saved tracks")
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("transcript.savedTracks")
            }
        }
        .task(id: refreshLanguages) {
            guard checkingLanguages else { return }
            let available = await Task.detached(priority: .userInitiated) {
                EditorModel.captionLanguages()
            }.value
            guard !Task.isCancelled else { return }
            languages = available
            if let closest = CaptionGenerationReview.language(for: language, available: available) {
                language = closest.id
            }
            checkingLanguages = false
        }
    }

    private func transcribe(_ request: TranscriptRequest) {
        guard !starting, !progress.isRunning, !checkingLanguages, languageProblem == nil,
              request.source == source, request.locale == speechLanguage?.locale else { return }
        starting = true
        model.player.pause()
        error = nil
        Task { @MainActor in
            defer { starting = false }
            await model.transcribe(request) { quietReplacement = $0 }
            showError()
        }
    }

    private var instructions: some View {
        VStack(spacing: 12) {
            Image(systemName: "text.quote").font(.title).foregroundStyle(sky)
            Text(source == nil ? "Edit the timeline through speech" : "Choose a passage to insert")
                .font(.headline)
            Text("Choose a file or the timeline and select the spoken language.")
            Text("Select words, then choose Assign speaker in Word options to label the voices.")
            if source == nil && model.untranscribedMedia.isEmpty {
                Text("No words found. Add a clip with speech or choose a source file.")
            }
        }
        .font(.subheadline)
        .multilineTextAlignment(.center)
        .foregroundStyle(.secondary)
        .padding()
    }

    @MainActor
    private func reload() async {
        let snapshot = input
        guard documentInput != snapshot else { return }
        document = nil
        documentInput = nil
        selection = nil
        correcting = false
        speakerChange = nil
        naming = nil
        matches = []
        query = ""
        jumpToFirstMatch = false
        let next = await Task.detached(priority: .userInitiated) {
            let included = snapshot.source.map { id in snapshot.files.filter { $0.key == id } } ?? snapshot.files
            let words = TimelineSpeech.words(snapshot.project, files: included)
            return TranscriptDocument(timeline: words, source: snapshot.source, files: snapshot.files,
                                      rate: snapshot.project.settings.frameRate, inferred: snapshot.inferred)
        }.value
        guard !Task.isCancelled, snapshot == input else { return }
        documentInput = snapshot
        document = next
        // Resume only after our own synchronous speaker edit. A different project,
        // source, or timeline edit invalidates all saved word positions.
        defer { resumeReview = nil }
        guard let resumeReview, resumeReview.input == snapshot,
              next.words.indices.contains(resumeReview.selection.upperBound) else {
            reviewingSpeakers = false
            lastConfirmation = nil
            return
        }
        if reviewFilter == .unresolved && !next.separatesCleared && !next.unresolved.isEmpty {
            reviewFilter = .unlabelled
        }
        if reviewFilter != .all && !next.runs(reviewFilter).isEmpty {
            selection = next.speakerPassage(from: resumeReview.selection, forward: true, filter: reviewFilter)
            if source == nil, let selection { model.editorSeek(next.words[selection.lowerBound].start) }
        } else {
            reviewFilter = .all
            selection = resumeReview.selection
        }
    }

    private var searchText: Binding<String> {
        Binding(get: { query }, set: { term in
            guard term != query else { return }
            selection = nil
            matches = []
            match = 0
            jumpToFirstMatch = !term.isEmpty
            query = term
        })
    }

    private func readerSelection(in doc: TranscriptDocument) -> Binding<ClosedRange<Int>?> {
        Binding(get: { selection }, set: { run in
            guard document?.id == doc.id, !correcting, speakerChange == nil else { return }
            // A selection made while search is running takes priority over its first result.
            jumpToFirstMatch = false
            selection = run
        })
    }

    private func reader(_ doc: TranscriptDocument, layout: TranscriptPanelLayout) -> some View {
        VStack(spacing: 4) {
            if reviewingSpeakers {
                TranscriptSpeakerReview(model: model, document: doc, selection: $selection,
                                        filter: $reviewFilter, source: source, stacked: layout.stackSearch) {
                    lastConfirmation = nil
                    reviewingSpeakers = false
                }
            } else {
                searchBar(doc, stacked: layout.stackSearch)
            }
            TranscriptReader(model: model, document: doc, selection: readerSelection(in: doc))
                .frame(maxWidth: .infinity, minHeight: layout.minimumReaderHeight, maxHeight: .infinity)
            if reviewingSpeakers {
                if let selection, doc.words.indices.contains(selection.upperBound) {
                    confirmationActions(selection, in: doc)
                    speakerActions(selection, in: doc)
                } else {
                    Text("Select words or tap a timecode.").font(.caption).foregroundStyle(.secondary)
                }
            } else {
                if let selection, doc.words.indices.contains(selection.upperBound) {
                    Text(source == nil ? "Lift leaves a gap. Delete closes it on all unlocked tracks."
                                       : "Place at the In mark or playhead. Overwrite replaces existing clips.")
                        .font(.caption).foregroundStyle(.secondary)
                    actions(selection, in: doc)
                } else {
                    Text("Tap a timecode to select a paragraph. Underlined words may need correction.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                EditorTransport(model: model, player: model.player).frame(height: 44)
            }
        }
    }

    private func searchBar(_ doc: TranscriptDocument, stacked: Bool) -> some View {
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
        return layout {
            TextField("Find words", text: searchText)
                .focused($searching)
                .submitLabel(.search)
                .onSubmit { searching = false }
                .onKeyPress(.escape) {
                    searching = false
                    return .handled
                }
                .padding(.horizontal, 8).frame(minHeight: 44)
                .background(card, in: .rect(cornerRadius: 5))
            HStack(spacing: 2) {
                if query.isEmpty {
                    Button {
                        model.player.pause()
                        reviewSpeakers = doc.usedByFile
                        reviewFilter = .all
                        if selection == nil {
                            if doc.separatesCleared { reviewFilter = .unresolved }
                            else if !doc.unlabelled.isEmpty { reviewFilter = .unlabelled }
                            else if !doc.detected.isEmpty { reviewFilter = .detected }
                            selection = doc.speakerPassage(from: nil, forward: true, filter: reviewFilter)
                            if source == nil, let selection { model.editorSeek(doc.words[selection.lowerBound].start) }
                        }
                        reviewingSpeakers = true
                    } label: {
                        Label("Speakers", systemImage: "person.2").font(.footnote.weight(.semibold))
                            .frame(minHeight: 44).padding(.horizontal, 6)
                    }.accessibilityLabel("Review speakers")
                } else {
                    if source == nil, !matches.isEmpty {
                        Button {
                            review(doc, runs: matches, term: query, ripple: true)
                        } label: {
                            Image(systemName: "checklist").frame(width: 44, height: 44)
                        }.accessibilityLabel("Review matches")
                    }
                    Text(matches.isEmpty ? "0" : "\(match + 1)/\(matches.count)")
                        .font(.caption.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7)
                    ForEach([-1, 1], id: \.self) { step in
                        Button {
                            jump(match + step, in: doc)
                        } label: {
                            Image(systemName: step < 0 ? "chevron.up" : "chevron.down").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel(step < 0 ? "Previous match" : "Next match")
                        .disabled(matches.isEmpty)
                    }
                }
            }
        }
        .task(id: query) {
            let term = query
            guard !term.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            let found = await Task.detached(priority: .userInitiated) {
                TranscriptSearch.matches(term, in: doc.words.map(\.text))
            }.value
            guard !Task.isCancelled, term == query, doc.id == document?.id else { return }
            matches = found
            if jumpToFirstMatch && !found.isEmpty { jump(0, in: doc) }
        }
    }

    private func updateConfirmation(in doc: TranscriptDocument, from run: ClosedRange<Int>, undo: Bool) {
        var next = doc
        if !undo { next.confirmDetected(run) }
        document = next
        documentInput = input
        if (!reviewFilter.isVoice && reviewFilter != .overlap) || next.position(of: run, in: reviewFilter) == nil {
            reviewFilter = next.detected.isEmpty ? .all : .detected
        }
        selection = undo || reviewFilter == .all ? run : next.speakerPassage(from: run, forward: true, filter: reviewFilter)
        if source == nil, let selection { model.editorSeek(next.words[selection.lowerBound].start) }
    }

    private func saveName(_ request: Naming, name: String) {
        guard let doc = document, doc.id == request.documentID else { return }
        namingTask?.cancel()
        namingTask = Task { @MainActor in
            do {
                try await model.nameIsolatedSpeaker(request.offer, name: name) {
                    reviewingSpeakers && canEdit(request.run, in: doc)
                }
                lastConfirmation = nil
                resumeReview = (input, request.run)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    @ViewBuilder
    private func confirmationActions(_ run: ClosedRange<Int>, in doc: TranscriptDocument) -> some View {
        let candidate = doc.detection(run)
        if candidate != nil || lastConfirmation != nil {
            HStack(spacing: 6) {
                if let candidate {
                    let names = store.all[candidate.mediaID]?.speakers ?? []
                    let name = names.indices.contains(candidate.speaker)
                        ? names[candidate.speaker].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                    let label = name.isEmpty ? "Speaker \(candidate.speaker + 1)" : name
                    let count = candidate.scope.sourceWords
                    VStack(alignment: .leading, spacing: 2) {
                        Text(label).fontWeight(.semibold).lineLimit(1)
                        Text("\(count) \(count == 1 ? "word" : "words") · \(candidate.scope.timelineWords) in timeline")
                            .lineLimit(2).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if let offer = store.isolatedSpeakers[candidate.mediaID]?[candidate.speaker],
                       let item = model.project.mediaItem(candidate.mediaID),
                       let file = store.all[candidate.mediaID] {
                        Button("Name") {
                            guard canEdit(run, in: doc) else { return }
                            model.speakerAudition.stop()
                            let scope = doc.renameScope(candidate.speaker, in: file)
                            let turns = offer.turns == 1 ? "1 passage" : "\(offer.turns) passages"
                            let detail = "\(item.name) · \(offer.input)\n\(turns) · \(scope.summary)\n"
                                + "Check this mic had one speaker. Only the existing group is renamed."
                            replacement = ""
                            naming = Naming(offer: offer, documentID: doc.id, run: run, detail: detail)
                        }
                        .accessibilityLabel("Name \(label) from \(offer.input)")
                    }
                    Button("Confirm") {
                        guard canEdit(run, in: doc) else { return }
                        model.speakerAudition.stop()
                        guard let token = store.confirmSpeaker(candidate.speaker, in: candidate.mediaID,
                                                               words: candidate.indices) else {
                            error = "Couldn’t save this confirmation. Reopen the project and check the transcript."
                            return
                        }
                        lastConfirmation = (token, run, doc)
                        updateConfirmation(in: doc, from: run, undo: false)
                    }
                    .accessibilityLabel("Confirm \(label)")
                    .accessibilityHint(candidate.scope.summary + " Uses these words as examples for later scans of this recording on this device.")
                } else {
                    Text("Last confirmation").foregroundStyle(.secondary)
                    Spacer()
                }
                if let lastConfirmation {
                    Button {
                        guard canEdit(run, in: doc) else { return }
                        model.speakerAudition.stop()
                        guard lastConfirmation.before.id == doc.id, store.undoConfirmation(lastConfirmation.token) else {
                            error = "Couldn’t undo this confirmation. Reopen the project and check the transcript."
                            return
                        }
                        self.lastConfirmation = nil
                        updateConfirmation(in: lastConfirmation.before, from: lastConfirmation.run, undo: true)
                    } label: {
                        Label("Undo", systemImage: "arrow.uturn.backward")
                    }.accessibilityLabel("Undo speaker confirmation")
                }
            }
            .font(.caption)
            .buttonStyle(TranscriptButtonStyle())
        }
    }

    private func speakerActions(_ run: ClosedRange<Int>, in doc: TranscriptDocument) -> some View {
        // Keep a numbered speaker available even after clearing its last word in this review.
        let remembered = doc.usedByFile.merging(reviewSpeakers) { $0.union($1) }
        let options = TranscriptSpeakerOptions(words: doc.words[run], files: store.all,
                                              used: doc.usedSpeakers, usedByFile: remembered)
        return HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text("\(run.count) selected").foregroundStyle(.secondary)
                if doc.includesOverlap(run) { Text("Times overlap").foregroundStyle(.orange) }
            }.font(.caption)
            Spacer(minLength: 0)
            if let paragraph = doc.paragraph(containing: run), paragraph != run {
                Button {
                    model.player.pause()
                    selection = paragraph
                } label: {
                    Image(systemName: "paragraphsign")
                }.accessibilityLabel("Select paragraph")
            }
            Button(role: .destructive) {
                prepareSpeaker(run, in: doc, index: nil, title: "Clear speaker?")
            } label: {
                Image(systemName: "person.crop.circle.badge.minus")
            }
            .accessibilityLabel("Clear speaker")
            .disabled(!options.canClear)
            Menu {
                speakerChoices(options, run: run, in: doc)
            } label: {
                ViewThatFits(in: .horizontal) {
                    Label("Assign speaker", systemImage: "person.crop.circle.badge.checkmark")
                        .fixedSize(horizontal: true, vertical: false)
                    Text("Assign")
                }
            }
            .accessibilityLabel("Assign speaker")
        }
        .lineLimit(1)
        .font(.footnote.weight(.semibold))
        .buttonStyle(TranscriptButtonStyle())
    }

    @ViewBuilder
    private func speakerChoices(_ options: TranscriptSpeakerOptions, run: ClosedRange<Int>,
                                in doc: TranscriptDocument) -> some View {
        speakerButtons(options, local: true, run: run, in: doc)
        if options.hasConflicts {
            Button("Conflicting speakers · select one recording") {}.disabled(true)
        }
        if options.shared.contains(where: { !$0.local }) {
            Section("Other recordings") { speakerButtons(options, local: false, run: run, in: doc) }
        }
        Button("New speaker") {
            guard let index = options.next else { return }
            prepareSpeaker(run, in: doc, index: index, title: "New speaker", newIn: options.media)
        }
        .disabled(options.next == nil)
        if !reviewingSpeakers {
            Button("Clear speaker", role: .destructive) {
                prepareSpeaker(run, in: doc, index: nil, title: "Clear speaker?")
            }
            .disabled(!options.canClear)
        }
    }

    private func speakerButtons(_ options: TranscriptSpeakerOptions, local: Bool,
                                run: ClosedRange<Int>, in doc: TranscriptDocument) -> some View {
        ForEach(options.shared.filter { $0.local == local }, id: \.index) { choice in
            let label = options.title(for: choice)
            Button(label) {
                prepareSpeaker(run, in: doc, index: choice.index, title: "Assign \(label)?",
                               newIn: choice.newIn, name: choice.name)
            }
        }
    }

    private func review(_ doc: TranscriptDocument, runs: [ClosedRange<Int>], term: String?, ripple: Bool) {
        guard source == nil, !runs.isEmpty, document?.id == doc.id, documentInput == input,
              model.isOpen, !model.isDragging, !progress.isRunning else { return }
        model.player.pause()
        removal = TranscriptRemoval(project: model.project, path: model.timelinePath, files: store.all,
                                    words: doc.timeline, selections: runs, query: term, ripple: ripple)
    }

    private func jump(_ index: Int, in doc: TranscriptDocument) {
        guard !matches.isEmpty, document?.id == doc.id, documentInput == input else { return }
        jumpToFirstMatch = false
        match = (index + matches.count) % matches.count
        let run = matches[match]
        selection = run
        if source == nil {
            model.player.pause()
            model.editorSeek(doc.words[run.lowerBound].start)
        }
    }

    private func actions(_ run: ClosedRange<Int>, in doc: TranscriptDocument) -> some View {
        let word = doc.words[run.lowerBound]
        return HStack(spacing: 5) {
            Text("\(run.count) selected").font(.caption).foregroundStyle(.secondary)
            Spacer()
            if let source {
                Button("Insert") { edit(run, in: doc) { model.insertSourceWords(run, of: source, mode: .insert) } }
                Button("Overwrite") { edit(run, in: doc) { model.insertSourceWords(run, of: source, mode: .overwrite) } }
            } else {
                Button("Lift") { review(doc, runs: [run], term: nil, ripple: false) }
                    .accessibilityHint("Leaves a gap across unlocked tracks.")
                Button("Delete", role: .destructive) { review(doc, runs: [run], term: nil, ripple: true) }
                    .accessibilityHint("Closes the gap across unlocked tracks.")
            }
            Menu {
                if source == nil {
                    Button("Mark In and Out") {
                        guard canEdit(run, in: doc) else { return }
                        model.markTranscriptRange(run)
                    }
                }
                Button("Copy text") { UIPasteboard.general.string = doc.words[run].map(\.text).joined(separator: " ") }
                Button("Correct word") {
                    guard canEdit(run, in: doc) else { return }
                    speaker = nil
                    replacement = word.text
                    correcting = true
                }
                .disabled(run.count != 1)
                if let paragraph = doc.paragraph(containing: run), paragraph != run {
                    Button("Select paragraph") {
                        guard canEdit(run, in: doc) else { return }
                        model.player.pause()
                        selection = paragraph
                    }
                    .accessibilityHint("Selects all the words under this timecode.")
                }
                let options = TranscriptSpeakerOptions(words: doc.words[run], files: store.all,
                                                      used: doc.usedSpeakers, usedByFile: doc.usedByFile)
                Menu("Assign speaker") {
                    speakerChoices(options, run: run, in: doc)
                }
                if let index = word.speaker, options.canRename {
                    Button("Rename speaker") {
                        guard canEdit(run, in: doc) else { return }
                        speaker = index
                        renameScope = store.all[word.mediaID].map { doc.renameScope(index, in: $0) }
                        let names = store.all[word.mediaID]?.speakers ?? []
                        replacement = names.indices.contains(index) ? names[index] : ""
                        correcting = true
                    }
                }
                Button("Clear selection") { selection = nil }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Word options")
        }
        .font(.footnote.weight(.semibold))
        .buttonStyle(TranscriptButtonStyle())
        .alert(speaker == nil ? "Correct word" : "Rename speaker", isPresented: $correcting) {
            TextField("Replacement", text: $replacement)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                guard canEdit(run, in: doc) else { return }
                if let speaker {
                    model.renameSpeaker(mediaID: word.mediaID, speaker: speaker,
                                        to: replacement.trimmingCharacters(in: .whitespacesAndNewlines))
                } else {
                    model.correctTranscriptWord(mediaID: word.mediaID, index: word.index, to: replacement)
                }
                showError()
            }
            .disabled(replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            if speaker != nil, let renameScope {
                Text(renameScope.summary + " Renames this speaker throughout the recording. This cannot be undone.")
            } else {
                Text("This changes the source transcript everywhere it appears and cannot be undone.")
            }
        }
    }

    private func prepareSpeaker(_ run: ClosedRange<Int>, in doc: TranscriptDocument, index: Int?,
                                title: String, newIn: Set<UUID> = [], name: String? = nil) {
        guard canEdit(run, in: doc) else { return }
        model.player.pause()
        model.speakerAudition.stop()
        replacement = ""
        let scope = doc.scope(of: run)
        let recording = scope.recordings == 1 ? model.project.mediaItem(doc.words[run.lowerBound].mediaID)?.name : nil
        speakerChange = SpeakerChange(documentID: doc.id, run: run, index: index, newIn: newIn,
                                      name: name, title: title, scope: scope, overlaps: doc.includesOverlap(run),
                                      recording: recording)
    }

    private func applySpeaker(_ change: SpeakerChange) {
        guard let doc = document, doc.id == change.documentID, canEdit(change.run, in: doc) else { return }
        let name = change.asksForName ? replacement : change.name
        guard savingSpeaker == nil else { return }
        savingSpeaker = Task { @MainActor in
            defer { savingSpeaker = nil }
            do {
                try await model.assignReviewedSpeaker(doc.sourceWords(in: change.run), speaker: change.index,
                                                      name: name, naming: change.newIn) {
                    canEdit(change.run, in: doc)
                }
                error = nil
                if reviewingSpeakers && documentInput != input {
                    lastConfirmation = nil
                    reviewSpeakers.merge(doc.usedByFile) { $0.union($1) }
                    resumeReview = (input, change.run)
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    // Exact snapshot equality includes timeline edits, nested path, speaker
    // decisions, source and the document used to present the selection.
    private func canEdit(_ run: ClosedRange<Int>, in doc: TranscriptDocument) -> Bool {
        model.isOpen && !model.isDragging && !progress.isRunning &&
            selection == run && document?.id == doc.id && documentInput == input
    }

    private func edit(_ run: ClosedRange<Int>, in doc: TranscriptDocument, _ perform: () -> Bool) {
        guard canEdit(run, in: doc) else { return }
        model.player.pause()
        if perform() { selection = nil }
        showError()
    }

    private func showError() {
        error = model.message
        model.message = nil
    }
}

private struct TranscriptButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(configuration.role == .destructive ? Color.red : Color.primary)
            .padding(.horizontal, 6)
            .frame(minWidth: 44, minHeight: 44)
            .background(Color.white.opacity(configuration.isPressed ? 0.16 : 0.07), in: .rect(cornerRadius: 5))
    }
}
