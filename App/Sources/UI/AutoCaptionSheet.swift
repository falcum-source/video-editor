import EditorCore
import SwiftUI

/// Only Automatic may use original recordings. Keep Full mix and selected
/// timeline tracks on the reviewed composition, even after a style change.
struct CaptionListeningPlan: Equatable {
    enum Source: String {
        case audio = "Timeline audio"
        case transcript = "Labelled transcript"
        case nested = "Nested transcript"
        case detect = "Detect speakers"

        var saved: Bool { self == .transcript || self == .nested }
    }

    let source: Source
    let listening: CaptionAudioChoice
    let dialogue: Bool
    let follow: Bool

    init(source: Source, listening: CaptionAudioChoice, dialogue: Bool, follow: Bool = true) {
        if dialogue && !source.saved {
            self.source = listening == .automatic ? .detect : .audio
        } else {
            self.source = source
        }
        self.listening = listening
        self.dialogue = dialogue
        self.follow = dialogue && follow
    }

    var requiresLocal: Bool { dialogue || source == .detect }

    func needsSpeech(missing: @autoclosure () -> Bool) -> Bool {
        source == .audio || (source == .detect && missing())
    }
}

struct CaptionPickerLayout {
    let area: CGSize
    let largeText: Bool
    let actionLine: CGFloat

    var tileWidth: CGFloat {
        // Fit both leading presets. Leave a tappable part of the next style
        // at ordinary text sizes, without shortening a large-text label.
        let available = area.width - 24
        let spacing: CGFloat = largeText ? 8 : 60
        let preferred: CGFloat = largeText ? 210 : 124
        return max(44, min(preferred, floor((available - spacing) / 2)))
    }

    var pinAction: Bool {
        // A large wrapped action must still leave room to drag the form.
        let lines: CGFloat = largeText ? 4 : 2
        return area.height >= max(46, actionLine * lines) + 12 + 104
    }
}

struct AutoCaptionButton: View {
    @ObservedObject var model: EditorModel
    let showsLabel: Bool
    let editorWidth: CGFloat
    @Binding var presented: Bool

    var body: some View {
        Button {
            model.player.pause()
            presented = true
        } label: {
            HStack(spacing: 5) {
                CaptionButtonIcon(progress: model.captionProgress)
                if showsLabel { Text("Captions").font(.footnote.weight(.medium)) }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Auto captions")
        .disabled(!model.isOpen || model.project.isEmpty || model.isImporting || model.isRecordingVoiceOver)
        .popover(isPresented: $presented) {
            AutoCaptionSheet(model: model, progress: model.captionProgress)
                .frame(idealWidth: CaptionPresentation.width, idealHeight: 432)
                .presentationCompactAdaptation(CaptionPresentation.prefersPopover(
                    width: editorWidth, pad: UIDevice.current.userInterfaceIdiom == .pad
                ) ? .popover : .sheet)
        }
    }
}

private struct CaptionButtonIcon: View {
    @ObservedObject var progress: CaptionProgress

    var body: some View {
        if progress.isRunning {
            ProgressView().controlSize(.small)
        } else {
            Image(systemName: "captions.bubble")
                .overlay(alignment: .topTrailing) {
                    if progress.reviewCount > 0 {
                        Circle().fill(.orange).frame(width: 7, height: 7).offset(x: 3, y: -3)
                    }
                }
        }
    }
}

struct AutoCaptionSheet: View {
    @StateObject private var playback = CaptionReviewPlayback()
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: EditorModel
    @ObservedObject var progress: CaptionProgress
    @ObservedObject private var transcripts: TranscriptStore
    @State private var microphoneChoices = CaptionMicrophoneChoices()
    @State private var stereoChoices: Set<CaptionStereoInput> = []
    @State private var unreadable: [MediaItem] = []

    private var pendingRecordings: [MediaItem] {
        detecting ? CaptionMicrophoneChoices.pending(in: model.project) : []
    }

    init(model: EditorModel, progress: CaptionProgress) {
        self.model = model
        self.progress = progress
        self.transcripts = model.transcripts
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    private typealias Source = CaptionListeningPlan.Source
    @State private var followSpeaker = true
    @State private var source = Source.audio
    @State private var listen = CaptionAudioChoice.automatic
    @State private var detection: Task<Void, Never>?
    @State private var generation: Task<Void, Never>?
    @State private var trackID: UUID?
    @State private var regroup = false
    @State private var translation: (request: CaptionTranslationRequest, path: [UUID])?
    @State private var selected = "clean"
    @State private var custom: TitleContent?
    @State private var editingStyle = false
    @AppStorage(CaptionSpeechPrivacy.key) private var onDeviceOnly = CaptionSpeechPrivacy.initial
    @State private var language = Locale.current.identifier.replacingOccurrences(of: "_", with: "-")
    @State private var languages: [RecognitionLanguage] = []
    @State private var loadedLanguages = false
    @State private var choosingLanguage = false
    @State private var submitting = false
    @State private var cancelling = false
    @State private var reviewingGaps = false
    @State private var wording: CaptionDraft?
    @State private var error: String?
    @State private var review: GenerationReview?

    private struct GenerationReview {
        let source: Source
        let path: [UUID]
        let project: Project
        let tracks: [Track]
        let warning: String?
        let files: [UUID: Transcript]?
        let localOnly: Bool
        let plan: CaptionListeningPlan
        let microphones: [UUID: Set<Int>]?
        let stereo: Set<CaptionStereoInput>

        var summary: String {
            var parts: [String] = []
            if let warning { parts.append(warning) }
            if !tracks.isEmpty {
                let count = tracks.count == 1 ? "One caption track is visible." : "\(tracks.count) caption tracks are visible."
                parts.append(count + " Existing clips and edits will be kept. Matching results won’t be added twice.")
                if tracks.allSatisfy(CaptionGenerationReview.canHide) {
                    parts.append("Show only this result hides earlier tracks in the same undo step.")
                }
            }
            return parts.joined(separator: " ")
        }
    }

    private var dialogue: Bool {
        if let custom { return GameDialogue.matches(custom) }
        return selected == GameDialogue.preset.id
    }

    private var plan: CaptionListeningPlan {
        CaptionListeningPlan(source: source, listening: listen, dialogue: dialogue, follow: followSpeaker)
    }

    private var needsSpeech: Bool {
        trackID == nil && plan.needsSpeech(missing: !model.untranscribedMedia.isEmpty)
    }

    private var privateSpeech: Bool { plan.requiresLocal || onDeviceOnly }

    private var selectedLanguage: RecognitionLanguage? {
        languages.first { $0.id == language }
    }

    private var languageProblem: String? {
        guard needsSpeech, loadedLanguages else { return nil }
        guard let selectedLanguage else { return "Choose a supported spoken language." }
        guard privateSpeech && !selectedLanguage.onDevice else { return nil }
        return "Choose a language marked On device. This language needs Apple’s servers."
    }

    // Compact presentations measured 42.25 pt for a 44 pt row. Keep the actual
    // target at least 44 pt after the system scales the sheet.
    private let controlHeight: CGFloat = 46
    @ScaledMetric(relativeTo: .subheadline) private var actionLine: CGFloat = 20
    private let slate = Color(red: 0.106, green: 0.118, blue: 0.149)
    private let sky = Color(red: 0.49, green: 0.75, blue: 1)
    private var busy: Bool { submitting || progress.isRunning }
    private var detecting: Bool { trackID == nil && plan.source == .detect }
    private var submitTitle: String {
        if trackID != nil { return "Apply to track" }
        return detecting || (dialogue && !source.saved) ? "Detect & generate captions" : "Generate captions"
    }

    var body: some View {
        VStack(spacing: 0) {
            if let translation {
                CaptionTranslationPanel(model: model, request: translation.request, path: translation.path,
                                        trackName: trackName(translation.request.track.id),
                                        back: { self.translation = nil }, done: { dismiss() })
            } else if choosingLanguage && needsSpeech && !busy {
                CaptionLanguagePicker(languages: languages, selected: language, privateOnly: privateSpeech,
                                      choose: { option in
                    guard option.onDevice || !privateSpeech else { return }
                    language = option.id
                    choosingLanguage = false
                }, back: { choosingLanguage = false })
            } else {
                panel
            }
        }
        .font(.footnote.weight(.medium))
        .buttonStyle(.plain)
        .tint(sky)
        .background(slate)
        .preferredColorScheme(.dark)
        .presentationBackground(slate)
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(432), .large])
        .presentationCornerRadius(18)
        .interactiveDismissDisabled(busy)
        .task { await model.restoreCaptionDrafts() }
        .task {
            guard !loadedLanguages else { return }
            #if DEBUG
            // Exercise both local and server-only rows without depending on
            // which speech packs the simulator happens to have installed.
            let arguments = ProcessInfo.processInfo.arguments
            if arguments.contains("-demo") && arguments.contains("-demoCaptionLanguages") {
                languages = [
                    RecognitionLanguage(id: "en-US", name: "English", onDevice: true),
                    RecognitionLanguage(id: "fr-FR", name: "French (France)", onDevice: true),
                    RecognitionLanguage(id: "fr-CA", name: "French (Canada)", onDevice: false)
                ]
                language = "en-US"
                loadedLanguages = true
                return
            }
            #endif
            let available = await Task.detached(priority: .userInitiated) {
                EditorModel.captionLanguages()
            }.value
            guard !Task.isCancelled else { return }
            languages = available
            if let closest = CaptionGenerationReview.language(for: language, available: available) {
                language = closest.id
            }
            loadedLanguages = true
        }
        .onDisappear {
            playback.stop()
            generation?.cancel()
            cancelDetection()
        }
        .onChange(of: scenePhase) { _, next in
            if next != .active { playback.stop() }
        }
        .onChange(of: busy) { _, active in
            if active { playback.stop() }
        }
        .onChange(of: progress.reviewCount) { _, count in
            playback.stop()
            if count == 0 { reviewingGaps = false; wording = nil }
        }
        .alert("Captions unavailable", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            if source == .nested || (source == .transcript && NestedCaptionInput.offered(in: model.project)) {
                Button("Switch to Timeline audio") {
                    error = nil
                    listen = .everything
                    source = .audio
                }
            }
            Button("OK") { error = nil }
        } message: {
            Text(error ?? "")
        }
        .sheet(isPresented: $editingStyle) {
            TitleStyleSheet(look: style.title, rate: model.project.settings.frameRate) { custom = $0 }
                .presentationDetents([.height(520), .large])
        }
    }

    private var panel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if !typeSize.isAccessibilitySize { Image(systemName: "captions.bubble").foregroundStyle(sky) }
                let heading = reviewingGaps ? "Review captions" : "Auto captions"
                ViewThatFits(in: .horizontal) {
                    Text(heading).fixedSize()
                    Text(reviewingGaps ? "Review" : "Captions").lineLimit(1).minimumScaleFactor(0.7)
                }
                .font(.subheadline.bold())
                .accessibilityLabel(heading)
                .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if !busy && !regroup && !reviewingGaps {
                    Button { editingStyle = true } label: {
                        Image(systemName: "slider.horizontal.3").font(.system(size: 17))
                            .foregroundStyle(sky).frame(width: controlHeight, height: controlHeight).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Customize style")
                }
                Button { dismiss() } label: {
                    Image(systemName: "xmark").font(.system(size: 17)).frame(width: controlHeight, height: controlHeight).contentShape(Rectangle())
                }
                .accessibilityLabel("Close")
                .keyboardShortcut(.cancelAction)
                .disabled(busy)
            }
            .padding(.leading, 14)
            .background(Color.white.opacity(0.04))
            Divider()
            if busy {
                transcription
            } else if reviewingGaps, let row = wording {
                CaptionDraftEditor(model: model, row: row, playback: playback, back: { playback.stop(); wording = nil }) {
                    guard model.isOpen, !model.isDragging, progress.reviewDrafts.contains(row) else { return }
                    model.player.pause()
                    model.select(row.id)
                    model.editorSeek(row.start)
                    dismiss()
                }
            } else if reviewingGaps {
                gapReview
            } else if regroup, let trackID {
                CaptionTimingPanel(model: model, trackID: trackID, back: { regroup = false }, done: { dismiss() })
            } else {
                options
            }
        }
    }

    private var gapReview: some View {
        let rate = model.project.settings.frameRate
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                if let warning = progress.draftWarning { Text(warning).foregroundStyle(.orange) }
                Text(progress.reviewDrafts.isEmpty ?
                     "Play the timeline mix or tap a time to jump. A checkmark clears only that reminder." :
                     "Draft lines are already on the timeline. Speech recognition didn’t confirm every word. Check each line before sharing.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let issue = playback.problem { Text(issue).foregroundStyle(.orange) }
                Button {
                    playback.stop()
                    reviewingGaps = false
                } label: {
                    Label("Change listening settings", systemImage: "slider.horizontal.3")
                        .foregroundStyle(sky)
                        .frame(maxWidth: .infinity, minHeight: controlHeight, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityHint("Review the language or audio tracks before generating captions again.")
                ForEach(progress.reviewDrafts) { row in
                    let stamp = rate.timecode(row.start)
                    Button {
                        guard progress.reviewDrafts.contains(row) else { return }
                        playback.stop()
                        wording = row
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Label("Draft", systemImage: "pencil").foregroundStyle(.orange)
                                Text(stamp).monospacedDigit()
                            }
                            Text(row.text).multilineTextAlignment(.leading)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: controlHeight, alignment: .leading)
                        .background(Color.white.opacity(0.055), in: .rect(cornerRadius: 4))
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Draft at \(stamp), \(row.text)")
                    .accessibilityHint("Check or correct this caption.")
                    .accessibilityIdentifier("captions.draft.\(stamp)")
                }
                if !progress.reviewDrafts.isEmpty, !progress.reviewGaps.isEmpty {
                    Text("Possible gaps · Play the timeline mix or jump to a time. A checkmark clears only that reminder.")
                        .foregroundStyle(.secondary).padding(.top, 6)
                }
                ForEach(progress.reviewGaps, id: \.start) { gap in
                    gapRow(gap, rate: rate)
                }
                Text("Reopen Auto captions on this device to review unchanged draft lines. Gap reminders clear on edits, switching sequences or leaving.")
                    .font(.caption).foregroundStyle(.secondary).padding(.top, 4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func gapRow(_ gap: TimeRange, rate: FrameRate) -> some View {
        let start = rate.timecode(rate.floor(gap.start))
        let end = rate.timecode(rate.ceil(gap.end))
        return HStack(spacing: 0) {
            CaptionListenButton(model: model, playback: playback, range: gap)
            Button {
                guard model.isOpen, !model.isDragging, progress.reviewGaps.contains(gap) else { return }
                playback.stop()
                model.player.pause()
                model.editorSeek(rate.floor(gap.start))
                dismiss()
            } label: {
                HStack(spacing: 4) {
                    ViewThatFits(in: .horizontal) {
                        Text("\(start) – \(end)").fixedSize()
                        VStack(alignment: .leading, spacing: 2) {
                            Text(start)
                            Text(end).foregroundStyle(.secondary)
                        }
                    }
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if !typeSize.isAccessibilitySize { Image(systemName: "arrow.up.right").foregroundStyle(sky) }
                }
                .frame(maxWidth: .infinity, minHeight: controlHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Check \(start) to \(end)")
            .accessibilityIdentifier("captions.gap.\(start)")
            .accessibilityHint("Closes Auto captions and moves the playhead to the start.")
            Button { progress.checkedGap(gap) } label: {
                Image(systemName: "checkmark").foregroundStyle(sky)
                    .frame(width: controlHeight, height: controlHeight).contentShape(Rectangle())
            }
            .accessibilityLabel("Mark gap at \(start) checked")
            .accessibilityHint("Clears only this reminder. No captions change.")
            .accessibilityIdentifier("captions.checked.\(start)")
        }
        .background(Color.white.opacity(0.055), in: .rect(cornerRadius: 4))
    }

    private var transcription: some View {
        ScrollView {
            VStack(spacing: 16) {
                let scanning = detection != nil && !progress.isPlacing
                CaptionJobProgress(progress: scanning ? model.transcriptProgress : progress,
                                   detecting: scanning, cancelling: cancelling, rate: model.project.settings.frameRate)
                Button(role: .cancel) {
                    if scanning {
                        cancelDetection()
                    } else {
                        cancelling = true
                        model.cancelCaptions()
                    }
                } label: {
                    Text(progress.isPlacing ? "Cancel captions" : (scanning ? "Cancel detection" : "Cancel transcription"))
                        .padding(.horizontal, 12).frame(minHeight: controlHeight)
                        .background(Color.white.opacity(0.07), in: .rect(cornerRadius: 5))
                }
                .disabled(cancelling || (!scanning && !progress.isRunning))
            }
            .padding(20)
        }
    }

    private var options: some View {
        GeometryReader { area in
            let layout = CaptionPickerLayout(area: area.size, largeText: typeSize.isAccessibilitySize,
                                             actionLine: actionLine)
            optionList(layout)
        }
    }

    private func optionList(_ layout: CaptionPickerLayout) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                presets(width: layout.tileWidth)
                VStack(spacing: 0) {
                    if let warning = progress.draftWarning { Text(warning).foregroundStyle(.orange) }
                    if trackID == nil, plan.source == .audio, progress.reviewCount > 0 {
                        Button { reviewingGaps = true } label: {
                            HStack {
                                Label(progress.reviewDrafts.isEmpty ? "Review possible gaps" : "Review captions", systemImage: "waveform").foregroundStyle(.orange)
                                Spacer(minLength: 0)
                                Text("\(progress.reviewCount)").monospacedDigit()
                                Image(systemName: "chevron.right").font(.caption2)
                            }
                            .padding(.horizontal, 10)
                            .frame(maxWidth: .infinity, minHeight: controlHeight)
                            .contentShape(Rectangle())
                        }
                        .accessibilityIdentifier("captions.reviewGaps")
                    }
                    Menu {
                        Picker("Track", selection: $trackID) {
                            Text("New captions track").tag(nil as UUID?)
                            ForEach(model.project.tracks) { track in
                                if track.clips.contains(where: { $0.title != nil }) {
                                    Text(trackName(track.id)).tag(Optional(track.id)).disabled(track.locked)
                                }
                            }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        field("Track", value: trackName(trackID))
                    }
                    .accessibilityIdentifier("captions.track")
                    if trackID != nil {
                        Button { regroup = true } label: {
                            field("Timing", value: "Regroup captions")
                        }
                        .accessibilityLabel("Regroup captions")
                    }
                    if let id = trackID ?? model.targetCaptionTrack {
                        CaptionSpeakerPicker(model: model, trackID: id)
                    }
                    if trackID == nil { sourceOptions }
                    if let id = trackID ?? model.targetCaptionTrack {
                        Button {
                            guard let request = CaptionTranslationRequest(project: model.project, trackID: id) else {
                                error = "This track has no enabled caption text to translate."
                                return
                            }
                            model.player.pause()
                            translation = (request, model.timelinePath)
                        } label: {
                            HStack(spacing: 8) {
                                Label("Translate captions", systemImage: "character.bubble")
                                Spacer(minLength: 0)
                                if trackID == nil {
                                    Text(trackName(id)).lineLimit(1).foregroundStyle(.secondary)
                                }
                                Image(systemName: "chevron.right").font(.caption2)
                            }
                            .padding(.horizontal, 10)
                            .frame(minHeight: controlHeight)
                            .contentShape(Rectangle())
                            .foregroundStyle(sky)
                        }
                        .accessibilityLabel("Translate captions")
                        .accessibilityValue(trackName(id))
                    }
                }
                .background(Color.white.opacity(0.055), in: .rect(cornerRadius: 10))
                if let languageProblem {
                    Text(languageProblem).font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !dialogue || trackID != nil || source.saved {
                    Text(guidance)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                        .accessibilityIdentifier("captions.guidance")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            if !layout.pinAction { submitButton }
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if layout.pinAction { submitButton }
        }
    }

    private var submitButton: some View {
        Button(action: reviewGeneration) {
            Text(submitTitle)
                .font(.subheadline.bold())
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(slate)
                .frame(maxWidth: .infinity, minHeight: controlHeight)
                .background(sky, in: .rect(cornerRadius: 10))
        }
        .disabled(!model.isOpen || model.isImporting || !pendingRecordings.isEmpty)
        .confirmationDialog("Review caption generation", isPresented: Binding(
            get: { review != nil }, set: { if !$0 { review = nil } }
        ), titleVisibility: .visible, presenting: review) { checked in
            if checked.warning != nil {
                Button(checked.plan.dialogue ? "Listen to full mix on device" : "Switch to Timeline audio") {
                    if checked.plan.dialogue { listen = .everything }
                    else { onDeviceOnly = true }
                    source = .audio
                }
            }
            if !checked.tracks.isEmpty && checked.tracks.allSatisfy(CaptionGenerationReview.canHide) {
                Button(checked.warning == nil ? "Show only this result" : "Use saved words and hide earlier tracks") {
                    submit(checked, hiding: checked.tracks)
                }
            }
            Button(checked.warning != nil ? "Use saved words anyway" : "Keep existing tracks visible") {
                submit(checked)
            }
            Button("Cancel", role: .cancel) {}
        } message: { checked in
            Text(checked.summary)
        }
        .padding(.horizontal, 12).padding(.bottom, 8).padding(.top, 4)
        .background(slate)
    }

    private var sourceName: String {
        dialogue && !source.saved ? Source.detect.rawValue : source.rawValue
    }

    @ViewBuilder
    private var sourceOptions: some View {
        if dialogue {
            Toggle(isOn: $followSpeaker) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Follow the speaker")
                    Text(followSpeaker ? "On device · Bottom centre if no match" : "On device · Bottom centre")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch).controlSize(.small)
            .padding(.horizontal, 10).padding(.vertical, 4).frame(minHeight: controlHeight)
            .accessibilityLabel("Follow the speaker")
            .accessibilityHint("Uses on-device tracking. Without a match the caption stays at bottom centre.")
            .accessibilityIdentifier("captions.followSpeaker")
        }
        Menu {
            Button(dialogue ? Source.detect.rawValue : Source.audio.rawValue) { source = .audio }
            Button(Source.transcript.rawValue) { source = .transcript }
            if NestedCaptionInput.offered(in: model.project) {
                Button(Source.nested.rawValue) { source = .nested }
            }
            if !dialogue {
                Button(Source.detect.rawValue) { source = .detect }
                    .disabled(!model.supportsSpeakerDetection)
            }
        } label: {
            field("Source", value: sourceName)
        }
        .accessibilityLabel("Source")
        .accessibilityValue(sourceName)
        .accessibilityIdentifier("captions.source")
        if source == .audio || (dialogue && source == .detect) {
            listeningOptions
            if dialogue {
                Text(guidance)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10).padding(.bottom, 6)
                    .accessibilityIdentifier("captions.guidance")
            }
        }
        if source == .audio && !dialogue {
            Toggle(isOn: $onDeviceOnly) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("On-device only")
                    Text(onDeviceOnly ? "Shared with Transcript" : "Apple may process speech online. Also applies to Transcript.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.switch).controlSize(.small)
            .padding(.horizontal, 10).frame(minHeight: controlHeight)
            .accessibilityIdentifier("captions.onDeviceOnly")
            .accessibilityHint("Also changes Transcript. When off, Apple may process speech on its servers.")
        }
        if detecting {
            let pending = pendingRecordings
            if pending.isEmpty {
                let recordings = CaptionMicrophoneChoices.recordings(in: model.project)
                if !recordings.isEmpty { microphoneMenu(recordings) }
                stereoOptions(stereoInputs)
            } else if pending == unreadable {
                Button { unreadable = [] } label: {
                    Label("Couldn’t read microphones. Retry", systemImage: "arrow.clockwise")
                        .foregroundStyle(sky).padding(.horizontal, 10).frame(minHeight: controlHeight)
                }
            } else {
                ProgressView("Checking microphones…")
                    .controlSize(.small).padding(.horizontal, 10).frame(minHeight: controlHeight)
                    .task(id: pending) {
                        // Discover legacy source tracks before the review snapshot and the speech prompt.
                        await model.fillAudioStreams(for: pending)
                        guard !Task.isCancelled, pending == pendingRecordings else { return }
                        unreadable = pending
                    }
            }
        }
        if needsSpeech {
            Button { choosingLanguage = true } label: {
                field("Spoken language", value: selectedLanguage?.name ?? (loadedLanguages ? "Choose language" : "Checking…"))
            }
            .disabled(!loadedLanguages)
            .accessibilityLabel("Spoken language")
            .accessibilityValue(selectedLanguage?.name ?? (loadedLanguages ? "Choose language" : "Checking…"))
        }
    }

    private var stereoInputs: [CaptionStereoInput] {
        let missing = Set(model.untranscribedMedia)
        var spoken: Set<UUID>?
        return model.project.media.compactMap { item in
            guard item.audioStreams?.contains(where: { $0.channels == 2 }) == true else { return nil }
            let saved = transcripts.transcript(item.id) != nil
            guard saved || missing.contains(item.id),
                  let input = CaptionStereoInput(item, hasTranscript: saved, saved: transcripts.sourceStreams(item.id),
                                                 selection: microphoneChoices.selection(item),
                                                 automatic: model.automaticSpeakerMicrophones(for: item)),
                  model.canSplitStereo(item, streams: [input.stream.index]) else { return nil }
            if saved {
                if spoken == nil { spoken = CaptionTranscript.spokenRecordings(model.project, files: transcripts.all) }
                guard spoken?.contains(item.id) == true else { return nil }
            }
            return input
        }
    }

    private func splitChoice(_ input: CaptionStereoInput) -> Binding<Bool> {
        Binding(get: { stereoChoices.contains(input) }, set: { enabled in
            if enabled { stereoChoices.insert(input) } else { stereoChoices.remove(input) }
        })
    }

    private func stereoOptions(_ inputs: [CaptionStereoInput]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let first = inputs.first {
                if inputs.count == 1 {
                    Toggle(isOn: splitChoice(first)) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("One mic on each side")
                            Text(first.name).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    .padding(.horizontal, 10).frame(minHeight: controlHeight)
                    .accessibilityIdentifier("captions.splitStereo")
                } else {
                    Menu {
                        ForEach(inputs) { input in
                            Toggle(input.name, isOn: splitChoice(input))
                                .menuActionDismissBehavior(.disabled)
                        }
                    } label: {
                        let count = stereoChoices.intersection(inputs).count
                        field("One mic on each side", value: count == 0 ? "Off" : "\(count) selected")
                    }
                    .accessibilityIdentifier("captions.splitStereo")
                }
                Text("Use only when each mic has its own channel. Leave off for regular stereo. Only speaker labels change.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10).padding(.bottom, 6)
            }
        }
        .onChange(of: inputs, initial: true) { _, valid in
            if !stereoChoices.isSubset(of: valid) { stereoChoices.formIntersection(valid) }
        }
    }

    private func microphoneMenu(_ recordings: [MediaItem]) -> some View {
        let editable = recordings.filter { transcripts.transcript($0.id) == nil }
        let custom = editable.compactMap { microphoneChoices.selection($0) }
        let summary = editable.isEmpty ? "Saved" : custom.isEmpty ? "Automatic"
            : editable.count == 1 ? "\(custom[0].count) selected" : "\(custom.count) custom"
        return VStack(alignment: .leading, spacing: 0) {
            Menu {
                ForEach(recordings) { item in
                    Section(item.name) {
                        if transcripts.transcript(item.id) != nil {
                            if let indices = transcripts.sourceStreams(item.id) {
                                ForEach(indices, id: \.self) { index in
                                    let name = item.audioStream(index).map(streamName) ?? "Unavailable track"
                                    Label("Saved · " + name, systemImage: "lock")
                                }
                            } else {
                                Label("Saved · Automatic", systemImage: "lock")
                            }
                        } else {
                            microphoneOptions(item)
                        }
                    }
                }
            } label: {
                field("Microphones", value: summary)
            }
            .accessibilityLabel("Microphones")
            .accessibilityValue(summary)
            .accessibilityIdentifier("captions.microphones")
            Text("Saved transcripts keep their words and microphone choices.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10).padding(.bottom, 6)
        }
    }

    private func streamName(_ stream: MediaAudioStream) -> String {
        guard let name = stream.name, !name.isEmpty else { return stream.label }
        return "\(stream.index + 1) · " + name
    }

    @ViewBuilder private func microphoneOptions(_ item: MediaItem) -> some View {
        let automatic = model.automaticSpeakerMicrophones(for: item)
        let explicit = microphoneChoices.selection(item)
        let current = explicit ?? automatic
        Button { microphoneChoices.reset(item.id) } label: {
            if explicit == nil { Label("Automatic", systemImage: "checkmark") }
            else { Text("Automatic") }
        }
        ForEach(model.audioStreams(of: item.id), id: \.index) { stream in
            let selected = current.contains(stream.index)
            Button {
                microphoneChoices.toggle(stream.index, for: item, automatic: automatic)
            } label: {
                if selected { Label(streamName(stream), systemImage: "checkmark") }
                else { Text(streamName(stream)) }
            }
            .disabled(selected && current.count == 1)
        }
    }

    private var listeningOptions: some View {
        let sources = model.captionAudioSources
        let label = listeningLabel(sources)
        return Menu {
            Button("Automatic") { listen = .automatic }
            Button("Full mix") { listen = .everything }
            if !sources.isEmpty {
                Section("Include tracks, even if muted") {
                    ForEach(sources) { track in
                        Toggle(isOn: selectedTrack(track.id)) {
                            let name = track.streams.isEmpty ? track.name : track.name + " · " + track.streams.joined(separator: ", ")
                            Label(name, systemImage: track.looksLikeVoice ? "mic" : "waveform")
                        }
                        .menuActionDismissBehavior(.disabled)
                    }
                }
            }
        } label: {
            field("Listen to", value: label)
        }
        .accessibilityLabel("Listen to")
        .accessibilityValue(label)
        .accessibilityHint(dialogue
            ? "Automatic uses original recordings, even on muted tracks. Full mix uses playback audio."
            : "Automatic favours voice tracks. Explicitly selected tracks include muted audio.")
        .accessibilityIdentifier("captions.listen")
    }

    private func listeningLabel(_ sources: [CaptionAudioSource]) -> String {
        switch listen {
        case .automatic: return dialogue ? "Automatic · Originals" : "Automatic"
        case .everything: return "Full mix"
        case .tracks(let ids):
            let chosen = sources.filter { ids.contains($0.id) }
            guard chosen.count == ids.count else { return "Check tracks" }
            return chosen.count == 1 ? chosen[0].name : "\(chosen.count) tracks"
        }
    }

    private func selectedTrack(_ id: UUID) -> Binding<Bool> {
        Binding(get: {
            guard case .tracks(let ids) = listen else { return false }
            return ids.contains(id)
        }, set: { selected in
            var tracks: [UUID] = []
            if case .tracks(let ids) = listen { tracks = ids.filter { $0 != id } }
            if selected { tracks.append(id) }
            listen = tracks.isEmpty ? .automatic : .tracks(tracks)
        })
    }

    private var guidance: String {
        if dialogue {
            if trackID != nil {
                return "Apply speaker outlines to the existing words and timing. Generate a new track for speaker detection and tracking."
            }
            if source == .nested { return "Uses one reviewed nested recording. No new listening. Speaker colours follow the saved labels." }
            if source == .transcript { return "Uses saved words and speaker labels. No new recognition." }
            if detecting {
                return needsSpeech
                    ? "Keeps saved words. Checks original recordings on device, even on muted tracks."
                    : "Uses saved words. Checks voices in original recordings on device, even on muted tracks."
            }
            if case .tracks = listen { return "On device · Only selected tracks, even when muted." }
            return "On device · Listens to the timeline as it plays."
        }
        if trackID != nil {
            return "Update the style and position of all titles on this track. Words, timing and speaker colours stay the same."
        }
        if source == .detect {
            let scope = needsSpeech ? "Language applies only to recordings without saved words." : "Uses saved words."
            return "Experimental · Speech stays on this device. " + scope
                + " Similar voices may be grouped together. Labels and manual clears stay. Review unlabelled passages in Transcript."
        }
        let availability = model.supportsSpeakerDetection ? "" : " Automatic speaker detection is unavailable."
        if source == .nested {
            return "Uses one nested recording with locally reviewed speakers and the same microphone. No new listening. For mixed or protected edits, choose Timeline audio."
        }
        if source == .transcript {
            if NestedCaptionInput.offered(in: model.project) {
                return "Labelled transcript skips nested sequences. Choose Nested transcript for one reviewed recording or Timeline audio for the full edit."
            }
            return "Uses saved words and speaker colours. Choose Timeline audio to listen again. Assign speakers in Layout → Transcript." + availability
        }
        let privacy = onDeviceOnly ? "Speech stays on this device. No server fallback."
            : "Apple may process audio on its servers, including when on-device recognition fails."
        if source == .audio, case .tracks = listen {
            return "Selected tracks are heard even when muted. " + privacy + availability
        }
        return privacy + availability
    }

    private func trackName(_ id: UUID?) -> String {
        guard let id, let index = model.project.tracks.firstIndex(where: { $0.id == id }) else {
            return "New captions track"
        }
        let track = model.project.tracks[index]
        return "\(index + 1) · \(track.name)\(track.locked ? " (locked)" : "")"
    }

    private func field(_ name: String, value: String) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                                                  : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Text(name).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                Text(value).multilineTextAlignment(.trailing)
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
            }
            .foregroundStyle(sky)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .frame(maxWidth: .infinity, minHeight: controlHeight, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityLabel(name)
        .accessibilityValue(value)
    }

    private func presets(width: CGFloat) -> some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 8) {
                    if let custom {
                        Button { editingStyle = true } label: { sample("Custom", custom, active: true, width: width) }
                            .accessibilityLabel("Edit custom style")
                            .accessibilityAddTraits(.isSelected)
                            .id("custom")
                    }
                    ForEach(CaptionStyles.ordered(EditorModel.captionPresets)) { preset in
                        let active = custom == nil && selected == preset.id
                        Button {
                            selected = preset.id
                            custom = nil
                        } label: {
                            sample(preset.name, preset.style.title, active: active, width: width)
                        }
                        .accessibilityLabel(preset.name)
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
            }
            .onChange(of: custom) { _, value in
                if value != nil { reader.scrollTo("custom", anchor: .leading) }
            }
        }
    }

    private func sample(_ name: String, _ look: TitleContent, active: Bool, width: CGFloat) -> some View {
        VStack(spacing: 0) {
            CaptionSample(look: look, animate: active, height: 54)
                .overlay(alignment: .topTrailing) {
                    if active {
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .bold))
                            .foregroundStyle(sky).padding(5)
                    }
                }
            Text(name)
                .font(.caption.weight(.medium))
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
        }
        .frame(width: width)
        .background(active ? sky.opacity(0.15) : Color.white.opacity(0.06))
        .clipShape(.rect(cornerRadius: 5))
        .overlay {
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(active ? sky : Color.white.opacity(0.1), lineWidth: active ? 2 : 1)
        }
    }

    private var style: CaptionStyle {
        let id = dialogue ? GameDialogue.preset.id : (selected == GameDialogue.preset.id ? "clean" : selected)
        var result = EditorModel.captionPresets.first { $0.id == id }?.style ?? CaptionStyle()
        if let custom { result.title = custom }
        return result
    }

    private func cancelDetection() {
        guard let detection, !cancelling else { return }
        cancelling = true
        detection.cancel()
        if !progress.isPlacing { model.cancelTranscription() }
    }

    private func reviewGeneration() {
        guard !busy, pendingRecordings.isEmpty else { return }
        let visible = trackID == nil ? model.project.captionTracks.filter { !$0.hidden } : []
        let saved = trackID == nil && plan.source != .audio
        // Detection transcribes missing files. Only review coverage once those words have arrived.
        let warning = saved && source != .nested && !(detecting && needsSpeech) ? model.captionTranscriptWarning : nil
        if let warning, CaptionTranscript.spokenRecordings(model.project, files: model.transcripts.all).isEmpty {
            error = warning
            return
        }
        // Explicit selection and Automatic can resolve to the same physical
        // track, but only the explicit choice confirms a microphone for censoring.
        let microphones = detecting ? microphoneChoices.resolved(in: model.project,
                                                                   missing: Set(model.untranscribedMedia)) : nil
        let checked = GenerationReview(source: source, path: model.timelinePath, project: model.project, tracks: visible, warning: warning,
                                       files: saved ? model.transcripts.all : nil,
                                       localOnly: privateSpeech || CaptionSpeechPrivacy.localOnly(), plan: plan,
                                       microphones: microphones, stereo: detecting ? stereoChoices : [])
        if !visible.isEmpty || warning != nil { review = checked }
        else { submit(checked) }
    }

    private func submit(_ checked: GenerationReview, hiding previous: [Track] = []) {
        guard !busy else { return }
        guard checked.plan == plan, checked.source == source,
              checked.path == model.timelinePath, CaptionInputs.match(model.project, checked.project),
              checked.files == nil || checked.files == model.transcripts.all else {
            error = "The timeline or transcript changed. Review the tracks again."
            return
        }
        if needsSpeech {
            guard loadedLanguages else {
                error = "Still checking speech languages. Try again in a moment."
                return
            }
            if let languageProblem {
                error = languageProblem
                return
            }
        }
        let locale = Locale(identifier: language)
        let localOnly = checked.localOnly || privateSpeech || CaptionSpeechPrivacy.localOnly()
        error = nil
        cancelling = false
        let style = self.style
        if let trackID {
            let clips = model.project.tracks.first { $0.id == trackID }?.clips ?? []
            let restyled = CaptionRestyle.applying(style, to: clips.compactMap(\.title))
            finish(model.restyleCaptions(trackID: trackID, style: restyled))
            return
        }
        switch checked.plan.source {
        case .audio:
            if case .tracks(let ids) = checked.plan.listening {
                let available = Set(model.captionAudioSources.map(\.id))
                guard !ids.isEmpty && ids.allSatisfy(available.contains) else {
                    error = "An audio track changed. Choose what to listen to again."
                    return
                }
            }
            submitting = true
            generation = Task { @MainActor in
                defer { generation = nil }
                guard !Task.isCancelled else { submitting = false; return }
                guard checked.path == model.timelinePath, CaptionInputs.match(model.project, checked.project) else {
                    submitting = false
                    error = "The timeline changed. Review the tracks again."
                    return
                }
                let added = await model.generateCaptions(locale: locale, style: style, listenTo: checked.plan.listening,
                                                         onDeviceOnly: localOnly, hiding: previous, reviewInSheet: true,
                                                         followSpeaker: checked.plan.follow)
                if added, progress.reviewCount > 0 {
                    submitting = false
                    reviewingGaps = true
                } else {
                    finish(added)
                }
            }
        case .transcript, .nested:
            submitting = true
            generation = Task { @MainActor in
                defer { generation = nil }
                guard !Task.isCancelled else { submitting = false; return }
                guard checked.path == model.timelinePath, CaptionInputs.match(model.project, checked.project),
                      checked.files == model.transcripts.all else {
                    submitting = false
                    error = "The timeline or transcript changed. Review the tracks again."
                    return
                }
                await addTranscript(style, allowPartial: checked.warning != nil, hiding: previous, plan: checked.plan)
            }
        case .detect:
            guard model.supportsSpeakerDetection else {
                error = "Automatic speaker detection is unavailable. Assign speakers in Layout → Transcript."
                return
            }
            guard !model.transcriptProgress.isRunning else {
                error = "Wait for transcription to finish before detecting speakers."
                return
            }
            submitting = true
            detection = Task { @MainActor in
                // Keep the controls locked until the engine has stopped, even if it finishes after Cancel.
                defer {
                    detection = nil
                    submitting = false
                    cancelling = false
                }
                guard !Task.isCancelled else { return }
                // Recheck the reviewed source after the task hop. A relink can retain its media ID.
                guard checked.path == model.timelinePath, CaptionInputs.match(model.project, checked.project), checked.files == model.transcripts.all,
                      checked.stereo == stereoChoices,
                      checked.stereo.isEmpty || checked.stereo.isSubset(of: stereoInputs),
                      let microphones = checked.microphones,
                      microphones == microphoneChoices.resolved(in: model.project,
                                                                 missing: Set(model.untranscribedMedia)) else {
                    microphoneChoices = CaptionMicrophoneChoices()
                    stereoChoices.removeAll()
                    error = "A recording or transcript changed. Check the microphone choices again."
                    return
                }
                let detected = await model.detectTimelineSpeakers(locale: locale, microphones: microphones,
                                                                   splitStereo: Set(checked.stereo.map(\.id)),
                                                                   gameDialogue: checked.plan.dialogue)
                guard !Task.isCancelled, !cancelling else { return }
                guard detected, model.isOpen else {
                    let fallback = checked.plan.dialogue
                        ? "Couldn’t find speech. Check the microphones or choose Full mix."
                        : "Couldn’t group speakers. Check the labels in Transcript or try Timeline audio."
                    finish(false, fallback: fallback)
                    return
                }
                guard checked.path == model.timelinePath, CaptionInputs.match(model.project, checked.project) else {
                    error = "The timeline changed. Review the tracks again."
                    return
                }
                if let warning = model.captionTranscriptWarning, checked.warning != warning {
                    // Show the newly saved words for review without running detection again.
                    source = .transcript
                    error = warning + (checked.plan.dialogue
                        ? " Review saved words or choose Detect speakers, then Full mix, to listen again."
                        : " Review the saved transcript or switch to Timeline audio to listen again.")
                    return
                }
                await addTranscript(style, allowPartial: checked.warning != nil, hiding: previous, plan: checked.plan)
            }
        }
    }

    private func addTranscript(_ style: CaptionStyle, allowPartial: Bool, hiding previous: [Track],
                               plan: CaptionListeningPlan) async {
        // Ordinary labels may be sparse. Dialogue repeats its own six inks for higher IDs.
        let nested = plan.source == .nested
        guard !model.transcripts.all.isEmpty else {
            submitting = false
            error = nested ? "No saved words were found. Choose Timeline audio to listen to this edit." :
                "Transcribe your recordings in Layout → Transcript first."
            return
        }
        let palette = plan.dialogue ? style : style.withSpeakerColors(count: 64)
        let added = await model.generateTranscriptCaptions(style: palette, allowPartial: allowPartial,
                                                           hiding: previous, followSpeaker: plan.follow, nested: nested)
        finish(added)
    }

    private func finish(_ changed: Bool, fallback: String = "Couldn’t create captions. Check the timeline and try again.") {
        defer { cancelling = false }
        submitting = false
        guard !Task.isCancelled, !cancelling else { return }
        if changed {
            dismiss()
        } else {
            // The editor's alert cannot present while this panel is open.
            let message = model.message
            model.message = nil
            error = message ?? fallback
        }
    }
}

private struct CaptionJobProgress: View {
    @ObservedObject var progress: CaptionProgress
    let detecting: Bool
    let cancelling: Bool
    let rate: FrameRate

    var body: some View {
        let label = progress.isPreparingAudio ? "Preparing reversed audio…" :
            progress.isFollowing ? "Following speakers…" : progress.isPlacing ? "Preparing captions…" :
            (detecting ? "Detecting speakers…" : "Transcribing timeline audio…")
        let window = detecting || cancelling || progress.isPreparingAudio || progress.isPlacing ? nil : progress.listeningWindow
        let status = cancelling ? "Cancelling…" : (window?.checking == true ? "Checking a gap on device…" : label)
        if progress.isRunning && !progress.isPreparingAudio && (!progress.isPlacing || progress.isFollowing) {
            ProgressView(value: progress.fraction) {
                Text(status)
            } currentValueLabel: {
                Text(progress.fraction.formatted(.percent))
            }
            if let window {
                Text("\(rate.timecode(rate.floor(window.range.start))) – \(rate.timecode(rate.ceil(window.range.end)))")
                    .monospacedDigit().foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("captions.activeWindow")
            }
        } else {
            ProgressView(status)
        }
    }
}
