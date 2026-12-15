import EditorCore
import SwiftUI

struct AutoCaptionButton: View {
    @ObservedObject var model: EditorModel
    let showsLabel: Bool
    @State private var presented = false

    var body: some View {
        Button {
            model.player.pause()
            presented = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "captions.bubble")
                if showsLabel { Text("Captions").font(.footnote.weight(.medium)) }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Auto captions")
        .disabled(!model.isOpen || model.project.isEmpty || model.isImporting || model.isRecordingVoiceOver)
        .popover(isPresented: $presented) {
            AutoCaptionSheet(model: model, progress: model.captionProgress)
                .frame(idealWidth: 360, idealHeight: 432)
                .presentationCompactAdaptation(.sheet)
        }
    }
}

struct AutoCaptionSheet: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var progress: CaptionProgress
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    private enum Source: String {
        case audio = "Timeline audio"
        case transcript = "Labelled transcript"
        case detect = "Detect speakers"
    }

    @State private var source = Source.audio
    @State private var listen = CaptionAudioChoice.automatic
    @State private var detection: Task<Void, Never>?
    @State private var trackID: UUID?
    @State private var regroup = false
    @State private var selected = "clean"
    @State private var custom: TitleContent?
    @State private var editingStyle = false
    @State private var language = Locale.current.identifier
    @State private var submitting = false
    @State private var cancelling = false
    @State private var error: String?
    @State private var review: GenerationReview?

    private struct GenerationReview {
        let project: Project
        let tracks: [Track]
        let warning: String?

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

    private var languages: [String] {
        let options = ["en-US", "en-GB", "es-ES", "es-MX", "de-DE", "fr-FR", "it-IT", "pt-BR",
                       "nl-NL", "ar-SA", "hi-IN", "zh-CN", "ja-JP", "ko-KR"]
        let current = Locale.current.identifier
        return [current] + options.filter { $0 != current.replacingOccurrences(of: "_", with: "-") }
    }

    private let slate = Color(red: 0.106, green: 0.118, blue: 0.149)
    private let sky = Color(red: 0.49, green: 0.75, blue: 1)
    private var busy: Bool { submitting || progress.isRunning }
    private var detecting: Bool { trackID == nil && source == .detect }
    private var submitTitle: String {
        if trackID != nil { return "Apply to track" }
        return detecting ? "Detect & generate captions" : "Generate captions"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "captions.bubble").foregroundStyle(sky)
                Text("Auto captions").font(.subheadline.bold()).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if !busy && !regroup {
                    Button { editingStyle = true } label: {
                        Image(systemName: "slider.horizontal.3")
                            .foregroundStyle(sky).frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Customize style")
                }
                Button { dismiss() } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Close")
                .disabled(busy)
            }
            .padding(.leading, 14)
            .background(Color.white.opacity(0.04))
            Divider()
            if busy {
                transcription
            } else if regroup, let trackID {
                CaptionTimingPanel(model: model, trackID: trackID, back: { regroup = false }, done: { dismiss() })
            } else {
                options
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
        .onDisappear(perform: cancelDetection)
        .alert("Captions unavailable", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK") { error = nil }
        } message: {
            Text(error ?? "")
        }
        .sheet(isPresented: $editingStyle) {
            TitleStyleSheet(look: style.title, rate: model.project.settings.frameRate) { custom = $0 }
                .presentationDetents([.height(520), .large])
        }
    }

    private var transcription: some View {
        ScrollView {
            VStack(spacing: 16) {
                CaptionJobProgress(progress: detection == nil ? progress : model.transcriptProgress,
                                   detecting: detection != nil, cancelling: cancelling)
                Button(role: .cancel) {
                    if detection != nil {
                        cancelDetection()
                    } else {
                        cancelling = true
                        model.cancelCaptions()
                    }
                } label: {
                    Text(detection == nil ? "Cancel transcription" : "Cancel detection")
                        .padding(.horizontal, 12).frame(minHeight: 44)
                        .background(Color.white.opacity(0.07), in: .rect(cornerRadius: 5))
                }
                .disabled(cancelling || (detection == nil && !progress.isRunning))
            }
            .padding(20)
        }
    }

    private var options: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                VStack(spacing: 0) {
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
                    if let clip = model.selectedClip, clip.title?.words.isEmpty == false,
                       trackID == nil || trackID == model.targetCaptionTrack {
                        CaptionSpeakerPicker(model: model, clip: clip)
                    }
                    if trackID == nil { sourceOptions }
                }
                .background(Color.white.opacity(0.055), in: .rect(cornerRadius: 10))
                if !detecting { presets }
                Text(guidance)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
                    .accessibilityIdentifier("captions.guidance")
                if detecting { presets }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Button(action: reviewGeneration) {
                Text(submitTitle)
                    .font(.subheadline.bold())
                    .foregroundStyle(slate)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(sky, in: .rect(cornerRadius: 10))
            }
            .disabled(!model.isOpen || model.isImporting)
            .confirmationDialog("Review caption generation", isPresented: Binding(
                get: { review != nil }, set: { if !$0 { review = nil } }
            ), titleVisibility: .visible, presenting: review) { checked in
                if checked.warning != nil {
                    Button("Switch to Timeline audio") { source = .audio }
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
            .padding(.horizontal, 12).padding(.bottom, 10).padding(.top, 6)
            .background(slate)
        }
    }

    @ViewBuilder
    private var sourceOptions: some View {
        Menu {
            Button(Source.audio.rawValue) { source = .audio }
            Button(Source.transcript.rawValue) { source = .transcript }
            Button(Source.detect.rawValue) { source = .detect }
                .disabled(!model.supportsSpeakerDetection)
        } label: {
            field("Source", value: source.rawValue)
        }
        .accessibilityLabel("Source")
        .accessibilityValue(source.rawValue)
        .accessibilityIdentifier("captions.source")
        if source == .audio { listeningOptions }
        if source != .transcript {
            Menu {
                Picker("Spoken language", selection: $language) {
                    ForEach(languages, id: \.self) { id in
                        Text(languageName(id)).tag(id)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                field("Spoken language", value: languageName(language))
            }
            .accessibilityLabel("Spoken language")
            .accessibilityValue(languageName(language))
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
        .accessibilityHint("Automatic favours voice tracks. Explicitly selected tracks include muted audio.")
        .accessibilityIdentifier("captions.listen")
    }

    private func listeningLabel(_ sources: [CaptionAudioSource]) -> String {
        switch listen {
        case .automatic: return "Automatic"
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
        if trackID != nil {
            return "Update the style and position of all titles on this track. Words, timing and speaker colours stay the same."
        }
        if source == .detect {
            return "Experimental · Speech stays on this device. Similar voices may be grouped together. Unclear words stay unlabelled. Review speakers in Transcript. Existing labels and manual clears are kept."
        }
        let availability = model.supportsSpeakerDetection ? "" : " Automatic speaker detection is unavailable."
        if source == .transcript {
            return "Uses saved words and speaker colours. Choose Timeline audio to listen again. Assign speakers in Layout → Transcript." + availability
        }
        let privacy = "Apple may process audio on its servers if on-device recognition is unavailable."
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

    private func languageName(_ id: String) -> String {
        Locale.current.localizedString(forIdentifier: id) ?? id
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
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityLabel(name)
        .accessibilityValue(value)
    }

    private var presets: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 8) {
                    if let custom {
                        Button { editingStyle = true } label: { sample("Custom", custom, active: true) }
                            .accessibilityLabel("Edit custom style")
                            .accessibilityAddTraits(.isSelected)
                            .id("custom")
                    }
                    ForEach(EditorModel.captionPresets) { preset in
                        let active = custom == nil && selected == preset.id
                        Button {
                            selected = preset.id
                            custom = nil
                        } label: {
                            sample(preset.name, preset.style.title, active: active)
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

    private func sample(_ name: String, _ look: TitleContent, active: Bool) -> some View {
        VStack(spacing: 0) {
            CaptionSample(look: look, animate: active).frame(height: 54).clipped()
            HStack(spacing: 4) {
                Text(name)
                Spacer(minLength: 0)
                if active { Image(systemName: "checkmark").foregroundStyle(sky) }
            }
            .font(.caption.weight(.medium))
            .padding(8)
        }
        .frame(width: typeSize.isAccessibilitySize ? 210 : 124)
        .background(active ? sky.opacity(0.15) : Color.white.opacity(0.06))
        .clipShape(.rect(cornerRadius: 5))
        .overlay {
            RoundedRectangle(cornerRadius: 5)
                .strokeBorder(active ? sky : Color.white.opacity(0.1), lineWidth: active ? 2 : 1)
        }
    }

    private var style: CaptionStyle {
        var result = EditorModel.captionPresets.first { $0.id == selected }?.style ?? CaptionStyle()
        if let custom { result.title = custom }
        return result
    }

    private func cancelDetection() {
        guard let detection, !cancelling else { return }
        cancelling = true
        detection.cancel()
        model.cancelTranscription()
    }

    private func reviewGeneration() {
        guard !busy else { return }
        let visible = trackID == nil ? model.project.captionTracks.filter { !$0.hidden } : []
        let warning = trackID == nil && source != .audio ? model.captionTranscriptWarning : nil
        let checked = GenerationReview(project: model.project, tracks: visible, warning: warning)
        if !visible.isEmpty || warning != nil { review = checked }
        else { submit(checked) }
    }

    private func submit(_ checked: GenerationReview, hiding previous: [Track] = []) {
        guard !busy else { return }
        guard model.project == checked.project else {
            error = "The timeline changed. Review the tracks again."
            return
        }
        error = nil
        cancelling = false
        let style = self.style
        if let trackID {
            var restyled = style
            // Keep the existing colour for each labelled voice, including manual corrections.
            var seen = Set<Int>()
            if let track = model.project.tracks.first(where: { $0.id == trackID }) {
                for clip in track.clips {
                    guard let title = clip.title else { continue }
                    let speakers = Set(title.words.compactMap(\.speaker))
                    guard speakers.count == 1, let speaker = speakers.first,
                          seen.insert(speaker).inserted else { continue }
                    restyled.speakerStyles.append(CaptionSpeakerStyle(speaker: speaker, color: title.color))
                }
            }
            finish(model.restyleCaptions(trackID: trackID, style: restyled.withSpeakerColors(count: 64)))
            return
        }
        switch source {
        case .audio:
            if case .tracks(let ids) = listen {
                let available = Set(model.captionAudioSources.map(\.id))
                guard !ids.isEmpty && ids.allSatisfy(available.contains) else {
                    error = "An audio track changed. Choose what to listen to again."
                    listen = .automatic
                    return
                }
            }
            submitting = true
            Task { @MainActor in
                let added = await model.generateCaptions(locale: Locale(identifier: language), style: style, listenTo: listen, hiding: previous)
                finish(added)
            }
        case .transcript:
            addTranscript(style, allowPartial: checked.warning != nil, hiding: previous)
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
                let detected = await model.detectTimelineSpeakers(locale: Locale(identifier: language))
                guard !Task.isCancelled, !cancelling else { return }
                guard detected, model.isOpen else {
                    finish(false, fallback: "Couldn’t group speakers. Check the labels in Transcript or try Timeline audio.")
                    return
                }
                addTranscript(style, allowPartial: checked.warning != nil, hiding: previous)
            }
        }
    }

    private func addTranscript(_ style: CaptionStyle, allowPartial: Bool, hiding previous: [Track]) {
        // IDs may be sparse or unnamed. Cover the full range supported by the palette.
        guard !model.transcripts.all.isEmpty else {
            submitting = false
            error = "Transcribe your recordings in Layout → Transcript first."
            return
        }
        finish(model.captionsFromTranscript(style: style.withSpeakerColors(count: 64), allowPartial: allowPartial, hiding: previous))
    }

    private func finish(_ changed: Bool, fallback: String = "Couldn’t create captions. Check the timeline and try again.") {
        submitting = false
        if changed {
            dismiss()
        } else {
            // The editor's alert cannot present while this panel is open.
            let message = model.message
            model.message = nil
            if !cancelling { error = message ?? fallback }
        }
    }
}

private struct CaptionJobProgress: View {
    @ObservedObject var progress: CaptionProgress
    let detecting: Bool
    let cancelling: Bool

    var body: some View {
        let label = detecting ? "Detecting speakers…" : "Transcribing timeline audio…"
        let status = cancelling ? "Cancelling…" : label
        if progress.isRunning {
            ProgressView(value: progress.fraction) {
                Text(status)
            } currentValueLabel: {
                Text(progress.fraction.formatted(.percent))
            }
        } else {
            ProgressView(status)
        }
    }
}
