import EditorCore
import SwiftUI

struct ExportSheet: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ExportDraft
    @State private var audioOnly = false
    @State private var sound = AudioExportFormat.m4a(.kbps256)
    @State private var range = ExportRange.whole
    @State private var showAdvanced = false
    @State private var platform: PlatformPreset?
    @State private var showQueue = false
    @State private var queueError: String?
    private struct SpeechReview {
        let project: Project
        let time: Time
        let queue: Bool
        let run: @MainActor () -> Void
    }
    @State private var speechReview: SpeechReview?
    @State private var reviewWords = false
    @State private var recordingReviews: [RecordingReview] = []
    @State private var job: ExportJob?
    @Environment(\.scenePhase) private var phase
    @State private var previous: DirectExportFile?
    @State private var burnIn = true
    @State private var embedSubtitles = false
    @State private var subtitleTrack: UUID?
    @State private var embedChapters = false

    init(model: EditorModel, exporter _: Exporter) {
        self.model = model
        _draft = State(initialValue: ExportDraft(project: model.rootProject.settings))
    }

    var body: some View {
        if let job {
            let restored = previous?.url == job.shareURL ? previous : nil
            ExportProgressScreen(job: job, previous: restored) { self.job = nil }
        } else {
            NavigationStack {
                Form {
                    if !recordingReviews.isEmpty {
                        ExportRecordingReview(model: model, reviews: $recordingReviews)
                    }
                    lastExport
                    Section(model.rootProject.name) {
                        Picker("Export type", selection: $audioOnly) {
                            Text("Video").tag(false)
                            Text("Audio only").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .frame(minHeight: 44)
                        if audioOnly && !ExportDraft.hasAudioSource(in: model.rootProject) {
                            Label("This project has no sound. Add audio in the editor or choose Video.", systemImage: "speaker.slash")
                                .font(.footnote)
                                .accessibilityIdentifier("export.noAudio")
                        } else if audioOnly {
                            Picker("Sound file", selection: $sound) {
                                ForEach(AACBitrate.allCases) { rate in
                                    let format = AudioExportFormat.m4a(rate)
                                    Text(format.title).tag(format)
                                }
                                Text(AudioExportFormat.wav.title).tag(AudioExportFormat.wav)
                            }
                            .frame(minHeight: 44)
                        } else {
                            presets
                            platformMenu
                        }
                        rangePicker
                    }
                    if !audioOnly {
                        if let platform, case .success(let output) = videoOutput {
                            PlatformChecks(model: model, preset: platform, settings: output.settings)
                        }
                        advanced
                        textTracks
                    }
                    otherExports
                    summary
                }
                .safeAreaInset(edge: .bottom, spacing: 0) { exportBar }
                .loadRecordingReviews(model, scope: .init(range: range, video: !audioOnly,
                                                          audio: audioOnly || draft.audio != .none), into: $recordingReviews)
                .scrollDismissesKeyboard(.interactively)
                .navigationDestination(isPresented: $showQueue) {
                    ExportQueueScreen(runner: model.exportQueue)
                }
                .alert("Couldn’t add export", isPresented: Binding(get: { queueError != nil },
                    set: { if !$0 { queueError = nil } })) {
                    Button("OK") {}
                } message: { Text(queueError ?? "") }
                .alert("Reverse can leave speech audible", isPresented: Binding(
                    get: { speechReview != nil }, set: { if !$0 { speechReview = nil } }
                ), presenting: speechReview) { check in
                    if model.timelinePath.isEmpty {
                        Button("Review in Auto censor") {
                            model.player.pause()
                            model.player.seek(to: check.time)
                            reviewWords = true
                        }
                    } else {
                        Button("Return to editor") { dismiss() }
                    }
                    Button(check.queue ? "Queue anyway" : "Export anyway", role: .destructive) {
                        guard check.project == model.rootProject, !model.isGone else {
                            queueError = "The timeline changed. Check the words and try again."
                            return
                        }
                        check.run()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { check in
                    let stamp = check.project.settings.frameRate.timecode(check.time)
                    Text("Check the main timeline near \(stamp). \(ReverseSpeech.notice)")
                }
                .sheet(isPresented: $reviewWords) {
                    AutoCensorPanel(model: model, store: model.transcripts)
                }
                .navigationTitle("Export")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button { showQueue = true } label: {
                            Label("Export queue", systemImage: "list.bullet.rectangle")
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel("Export queue")
                    }
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }.frame(minHeight: 44)
                    }
                }
            }
            .onAppear {
                if let current = model.exportJob, current.state.isRunning { job = current }
            }
            .task(id: phase) {
                guard phase == .active, let last = model.exportJob, last.state == .finished else { return }
                let candidate = await DirectExportFile.available(for: last)
                guard !Task.isCancelled, last === model.exportJob else { return }
                previous = candidate
            }
        }
    }

    @ViewBuilder private var lastExport: some View {
        if let previous, let last = model.exportJob, last.shareURL == previous.url {
            Section {
                Button {
                    guard last === model.exportJob else { self.previous = nil; return }
                    job = last
                } label: {
                    Label("Save or share last export", systemImage: "square.and.arrow.up")
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("export.previous")
            } footer: {
                Text(previous.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
            }
        }
    }

    @ViewBuilder private var rangePicker: some View {
        if !model.timelinePath.isEmpty {
            Text("Video, audio, animation and text use the main timeline. Stills use the open sequence.")
                .font(.footnote).foregroundStyle(.secondary)
        } else if model.selectedClip != nil || model.markedRange != nil {
            Picker("Include", selection: $range) {
                Text("Whole timeline").tag(ExportRange.whole)
                if let marks = model.markedRange {
                    Text("In to Out").tag(ExportRange.range(marks))
                }
                if let clip = model.selectedClip {
                    Text("Selected clip’s time span").tag(ExportRange.clip(clip.id))
                }
            }
            .frame(minHeight: 44)
            if case .clip = range {
                Text("Includes every visible and audible track during that clip.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var otherExports: some View {
        Section("Other exports") {
            NavigationLink {
                StillExportScreen(model: model, range: range)
            } label: { destination("Still images", "camera") }
            NavigationLink {
                AnimatedExportScreen(model: model, range: range, job: $job)
            } label: { destination("Animated image", "photo.stack") }
            NavigationLink {
                SubtitleExportScreen(model: model, range: range)
            } label: { destination("Subtitles", "captions.bubble") }
            NavigationLink {
                ChapterExportScreen(model: model, range: range)
            } label: { destination("YouTube chapters", "bookmark") }
        }
    }

    private func destination(_ label: String, _ symbol: String) -> some View {
        Label(label, systemImage: symbol)
            .frame(minHeight: 44)
            .accessibilityLabel(label)
    }

    private var activeTrack: UUID? {
        CaptionExport.selection(in: model.subtitleTracks, explicit: subtitleTrack)?.id
    }

    @ViewBuilder private var textTracks: some View {
        let file = draft.needsMOV ? ExportFileType.mov : draft.fileType
        let captions = model.rootProject.captionTracks
        let tracks = model.subtitleTracks
        let chapters = !model.rootProject.chapters(range: range).isEmpty
        let supportsSubtitles = !tracks.isEmpty && model.canEmbedSubtitles(file)
        let supportsChapters = chapters && model.canEmbedChapters(file)
        if !captions.isEmpty || supportsSubtitles || supportsChapters || embedSubtitles || embedChapters {
            Section("In the video file") {
                if !captions.isEmpty {
                    Toggle("Burn in captions", isOn: $burnIn)
                }
                if supportsSubtitles || embedSubtitles {
                    Toggle("Embed switchable subtitles", isOn: $embedSubtitles)
                    if embedSubtitles {
                        Picker("Subtitle track", selection: Binding(get: { activeTrack }, set: { subtitleTrack = $0 })) {
                            if activeTrack == nil { Text("Choose a track").tag(nil as UUID?) }
                            ForEach(tracks) { track in
                                Text(track.hidden ? "\(track.name) (hidden)" : track.name).tag(Optional(track.id))
                            }
                        }
                        if tracks.contains(where: { $0.id == activeTrack && $0.hidden }) {
                            Text("Viewers can turn on this hidden text in the exported video.")
                                .font(.footnote).foregroundStyle(.orange)
                        } else if burnIn && captions.contains(where: { $0.id == activeTrack }) {
                            Text("Turn off Burn in captions to avoid showing the words twice when subtitles are on.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                if supportsChapters || embedChapters {
                    Toggle("Embed marker chapters", isOn: $embedChapters)
                }
            }
            .environment(\.defaultMinListRowHeight, 44)
        }
    }

    private var advanced: some View {
        Section {
            Button {
                showAdvanced.toggle()
            } label: {
                HStack {
                    Label("Advanced settings", systemImage: "slider.horizontal.3")
                    Spacer()
                    Image(systemName: showAdvanced ? "chevron.up" : "chevron.down")
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
            }
            .accessibilityValue(showAdvanced ? "Expanded" : "Collapsed")
            if showAdvanced {
                if draft.audio != .none && !ExportDraft.hasAudioSource(in: model.rootProject) {
                    Text("This project has no sound to include in the video.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ExportAdvancedOptions(draft: $draft, codecs: model.exportCodecs)
            }
        }
    }

    private var platformMenu: some View {
        let options = model.platformPresets
        return Menu {
            if platform != nil {
                Button("Keep settings without site checks") { platform = nil }
            }
            // Every preset already names its site. Keep the portrait presets together
            // at the top even when the system opens the menu above the button.
            ForEach(options) { preset in
                Button(preset.title) {
                    draft = ExportDraft(preset.settings, project: model.rootProject.settings)
                    platform = preset
                }
            }
        } label: {
            LabeledContent("Publish to", value: platform?.title ?? "Choose a site")
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Platform preset")
        .accessibilityValue(platform?.title ?? "Choose a site")
    }

    private var presets: some View {
        let presets = model.exportPresets
        let settings = try? draft.settings()
        let current = presets.first { $0.settings == settings }
        let title = settings == ExportSettings() ? "Match project" : current?.title ?? "Custom"
        return Menu {
            Button("Match project") { platform = nil; draft = ExportDraft(project: model.rootProject.settings) }
            ForEach(presets) { preset in
                Button(preset.title) {
                    platform = nil
                    draft = ExportDraft(preset.settings, project: model.rootProject.settings)
                }
            }
        } label: {
            LabeledContent("Preset") {
                HStack {
                    Text(title).multilineTextAlignment(.trailing)
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Export preset")
        .accessibilityValue(title)
        .accessibilityIdentifier("Export preset")
    }

    private var summary: some View {
        Section("Output") {
            if let span = range.resolve(in: model.rootProject) {
                LabeledContent("Duration", value: model.rootProject.settings.frameRate.timecode(span.duration))
                    .monospacedDigit()
            }
            if !audioOnly, case .success(let output) = videoOutput {
                let video = output.video
                let fps = video.frameRate.framesPerSecond.formatted(.number.precision(.fractionLength(0...3)))
                LabeledContent("Picture", value: "\(video.width) × \(video.height) · \(fps) fps")
                let rate = Double(video.videoBitsPerSecond) / 1_000_000
                let mbps = rate.formatted(.number.precision(.fractionLength(0...2)))
                LabeledContent("Video", value: "\(video.codec.title) · \(mbps) Mbps")
                LabeledContent("Dynamic range", value: video.dynamicRange.title)
                LabeledContent("Audio", value: video.audio.title)
                LabeledContent("File", value: video.fileType.title)
            }
        }
    }

    private var exportBar: some View {
        VStack {
            if audioOnly {
                let audio = AudioExportSettings(format: sound, range: range)
                if let span = try? audio.resolvedRange(for: model.rootProject) {
                    if ExportDraft.hasAudioSource(in: model.rootProject) {
                        let bytes = audio.estimatedFileSize(duration: span.duration)
                        start(bytes: bytes) { model.exportAudio(settings: audio) }
                    } else {
                        Button { audioOnly = false } label: {
                            Text("Switch to video").frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    Text(ExportSettingsError.emptyRange.localizedDescription)
                }
            } else {
                switch videoOutput {
                case .success(let output):
                    if let platform, let warning = model.platformWarnings(platform, settings: output.settings).first(where: { $0.isBlocking }) {
                        Text(warning.message).font(.footnote).foregroundStyle(.orange)
                        Button("Export without site checks") { self.platform = nil }.frame(minHeight: 44)
                    } else {
                        start(bytes: output.video.estimatedFileSize, queued: output.settings) {
                            model.export(settings: output.settings)
                        }
                    }
                case .failure(let error):
                    Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private var videoOutput: Result<(settings: ExportSettings, video: ResolvedExport), Error> {
        Result {
            var settings = try draft.settings(range: range)
            settings.includeCaptions = burnIn
            if embedSubtitles {
                guard model.canEmbedSubtitles(settings.fileType) else { throw ExportTextTrack.Role.subtitles.unavailable }
                guard let trackID = activeTrack else {
                    throw ExportError.failed("Choose a subtitle track or turn off switchable subtitles.")
                }
                settings.embedSubtitles = true
                settings.subtitleTrackID = trackID
            }
            if embedChapters {
                guard !model.rootProject.chapters(range: range).isEmpty else {
                    throw ExportError.failed("Choose a range with markers or turn off Embed marker chapters.")
                }
                guard model.canEmbedChapters(settings.fileType) else { throw ExportTextTrack.Role.chapters.unavailable }
                settings.embedChapters = true
            }
            return (settings, try ExportDraft.output(settings, for: model.rootProject))
        }
    }

    @MainActor
    private func checkSpeech(queue: Bool, run: @escaping @MainActor () -> Void) {
        guard job == nil, !showQueue, speechReview == nil else { return }
        let project = model.rootProject
        if let time = ReverseSpeech.first(in: project, range: range, audio: audioOnly || draft.audio != .none) {
            speechReview = SpeechReview(project: project, time: time, queue: queue, run: run)
        } else {
            run()
        }
    }

    private func start(bytes: Int64, queued: ExportSettings? = nil, action: @escaping @MainActor () -> ExportJob) -> some View {
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return Group {
            LabeledContent("Estimated size", value: size)
                .fontWeight(.semibold)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Estimated size")
                .accessibilityValue(size)
                .accessibilityIdentifier("Export estimate")
            HStack(spacing: 10) {
                if let queued {
                    Button {
                        checkSpeech(queue: true) {
                            do {
                                let name = platform?.title ?? queued.codec.title
                                try model.queueExport(settings: queued, title: name, presetID: platform?.id)
                                showQueue = true
                            } catch { queueError = error.localizedDescription }
                        }
                    } label: {
                        Label("Add to queue", systemImage: "text.badge.plus")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                }
                Button {
                    checkSpeech(queue: false) { job = action() }
                } label: {
                    Label("Start export", systemImage: audioOnly ? "waveform" : "film")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
            }
            .disabled(model.rootProject.isEmpty || model.isImporting)
        }
    }
}
