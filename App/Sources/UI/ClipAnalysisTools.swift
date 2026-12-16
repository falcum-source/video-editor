import EditorCore
import SwiftUI

struct StreamPicker: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    let close: () -> Void

    var body: some View {
        let streams = model.audioStreams(of: clip.mediaID)
        if streams.count > 1, let current = model.audioStream(of: clip.id) {
            Menu {
                Picker("Play", selection: Binding(get: { current }, set: { index in
                    model.player.pause()
                    model.setAudioStream(index, clipID: clip.id)
                    close()
                })) {
                    ForEach(streams, id: \.index) { stream in
                        Label([stream.label, stream.language].compactMap { $0 }.joined(separator: " · "),
                              systemImage: stream.namedLikeVoice ? "mic" : "waveform")
                            .tag(stream.index)
                    }
                    Text("All tracks mixed").tag(Clip.allAudioStreams)
                }
                Divider()
                Button("Separate audio tracks") {
                    model.player.pause()
                    model.separateAudioStreams(clipID: clip.id)
                    close()
                }
                Button("Merge audio tracks") {
                    model.player.pause()
                    model.mergeAudioStreams(clipID: clip.id)
                    close()
                }
            } label: {
                HStack {
                    Label(streams.first { $0.index == current }?.label ?? "All tracks mixed", systemImage: "waveform")
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                }
                .frame(minHeight: 44)
            }
            .accessibilityLabel("Audio track")
            .accessibilityValue(streams.first { $0.index == current }?.label ?? "All tracks mixed")
            .accessibilityIdentifier("clips.stream")
        }
    }
}

struct MusicLengthPanel: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    @ObservedObject var progress: AudioAnalysisProgress
    let close: () -> Void
    @State private var end: MusicRemixEnd? = .videoEnd
    @State private var length = "30"
    @State private var fade = MusicRemixCrossfade.short
    @State private var reference = 0
    @State private var task: Task<Void, Never>?
    @State private var issue: String?
    @State private var running = false

    private var target: MusicRemixTarget? {
        if let end { return model.remixTarget(end) }
        guard let seconds = try? Double(length, format: .number), seconds > 0, seconds <= 86400 else { return nil }
        return .duration(Time(seconds: seconds))
    }

    var body: some View {
        let range = target.flatMap { try? model.project.musicRemixRange(of: clip.id, target: $0) }
        let streams = model.audioStreams(of: clip.mediaID)
        let beatSource = clip.playsAllAudioStreams ? reference : clip.audioStreamIndex
        ScrollView {
            VStack(spacing: 8) {
                if streams.count > 1 {
                    if clip.playsAllAudioStreams {
                        Picker("Find beats in", selection: $reference) {
                            ForEach(streams, id: \.index) { Text($0.label).tag($0.index) }
                        }
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("remix.reference")
                        .disabled(running)
                        Text("All tracks will play together.").font(.footnote)
                    } else if let stream = streams.first(where: { $0.index == beatSource }) {
                        Label(stream.label, systemImage: "music.note")
                    }
                }
                Picker("End at", selection: $end) {
                    ForEach(MusicRemixEnd.allCases) { Text($0.title).tag(Optional($0)) }
                    Text("Duration").tag(nil as MusicRemixEnd?)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .accessibilityLabel("End at")
                .frame(minHeight: 44)
                .accessibilityIdentifier("remix.end")
                .disabled(running)
                if end == nil {
                    TextField("Seconds", text: $length)
                        .disabled(running)
                        .keyboardType(.decimalPad).textFieldStyle(.roundedBorder)
                        .frame(minHeight: 44).accessibilityLabel("Duration in seconds")
                }
                Picker("Crossfade", selection: $fade) {
                    Text("No fade").tag(MusicRemixCrossfade.none)
                    Text("Short").tag(MusicRemixCrossfade.short)
                    Text("One beat").tag(MusicRemixCrossfade.beat)
                }
                .pickerStyle(.segmented)
                .frame(minHeight: 44)
                .disabled(running)
                Text("Remix uses the whole recording and replaces the clip with grouped cuts. Remove clip keyframes first.")
                    .font(.footnote).foregroundStyle(.secondary)
                if let issue { Text(issue).font(.footnote).foregroundStyle(.orange) }
                if running {
                    ProgressView("Remixing the music", value: progress.fraction)
                    Button("Cancel") { task?.cancel(); model.cancelAudioAnalysis() }.frame(minHeight: 44)
                } else if let range, let target {
                    Button {
                        running = true
                        issue = nil
                        let settings = MusicRemixSettings(crossfade: fade)
                        let path = model.timelinePath
                        let initial = model.project.mediaItem(clip.mediaID)
                        let selected = model.selection
                        task = Task { @MainActor in
                            guard !Task.isCancelled, model.timelinePath == path,
                                  model.project.clip(clip.id) == clip,
                                  model.selection == selected, model.project.mediaItem(clip.mediaID) == initial,
                                  (try? model.project.musicRemixRange(of: clip.id, target: target)) == range else {
                                running = false
                                if !Task.isCancelled { issue = RemixRequest.Failure.changed.message }
                                return
                            }
                            let plan = await model.remixMusic(clipID: clip.id, to: target,
                                                              reference: beatSource, settings: settings)
                            running = false
                            guard !Task.isCancelled else { return }
                            guard plan != nil else { issue = model.message; return }
                            close()
                        }
                    } label: {
                        Text("Remix to \(range.duration.seconds, specifier: "%.1f") s")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent).disabled(progress.isRunning)
                } else {
                    Text(end == nil ? "Enter a duration up to 86,400 seconds." : EditorModel.describeRemix(MusicRemixError.noTarget))
                        .font(.footnote)
                }
            }
            .padding(14)
        }
        .onDisappear { task?.cancel() }
        .navigationTitle("Remix to length")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .navigationBarBackButtonHidden(running)
        .interactiveDismissDisabled(running)
    }
}

struct HighlightPanel: View {
    let model: EditorModel
    let clip: Clip
    @ObservedObject var progress: HighlightProgress
    let close: () -> Void
    @State private var options = HighlightOptions()
    @State private var signals: HighlightSignals?
    @State private var review: HighlightReview?
    @State private var scored: HighlightOptions?
    @State private var omitted = Set<Time>()
    @State private var phrases = ""
    @State private var showCues = false
    @State private var fade: Double = 0.5
    @State private var scanID = UUID()

    private struct Request: Equatable {
        let options: HighlightOptions
        let scanID: UUID
    }
    @State private var running = false

    var body: some View {
        ScrollView {
            VStack(spacing: 6) {
                controls.disabled(running)
                if running {
                    ProgressView(progress.phase?.title ?? "Reading clip", value: progress.fraction)
                    Button("Cancel") { model.cancelHighlights() }.frame(minHeight: 44)
                } else if signals != nil {
                    if scored == options, let review {
                        results(review)
                    } else { ProgressView("Ranking moments") }
                } else {
                    Button {
                        running = true
                        Task { @MainActor in
                            model.player.pause()
                            signals = await model.highlightSignals(of: clip.mediaID, options: options)
                            scanID = UUID()
                            running = false
                            if signals == nil, model.message != nil { close() }
                        }
                    } label: {
                        Text("Analyse clip").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent).disabled(progress.isRunning)
                }
            }
            .font(.subheadline)
            .padding(14)
        }
        .navigationTitle("Find highlights")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .navigationBarBackButtonHidden(running)
        .interactiveDismissDisabled(running)
        .onChange(of: options) { previous, next in
            if previous.region != next.region || previous.voiceStream != next.voiceStream ||
                previous.readPicture != next.readPicture {
                signals = nil
                review = nil
                scored = nil
            }
        }
        .task(id: Request(options: options, scanID: scanID)) {
            guard let signals else { return }
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            let words = model.transcript(of: clip.mediaID)?.words ?? []
            let rate = model.project.settings.frameRate
            let settings = options
            let range = clip.sourceRange
            let result = await Task.detached(priority: .userInitiated) {
                HighlightReview(signals: signals, words: words, options: settings, range: range, rate: rate)
            }.value
            guard !Task.isCancelled else { return }
            omitted.formIntersection(result.items.map(\.peak))
            review = result
            scored = settings
        }
    }

    @ViewBuilder private var controls: some View {
        if model.project.mediaItem(clip.mediaID)?.kind == .video {
            HStack {
                Text("Watch kill feed")
                Spacer()
                Picker("Watch kill feed", selection: $options.region) {
                    Text("Off").tag(nil as HighlightRegion?)
                    Text("Top right").tag(Optional(HighlightRegion.topRightFeed))
                    Text("Top left").tag(Optional(HighlightRegion.topLeftFeed))
                }.labelsHidden().frame(minHeight: 44)
            }
        }
        let streams = model.audioStreams(of: clip.mediaID)
        if streams.count > 1 {
            Picker("Voice track", selection: $options.voiceStream) {
                Text("Automatic (last track)").tag(nil as Int?)
                ForEach(streams, id: \.index) { stream in
                    Text(stream.label).tag(Optional(stream.index))
                }
            }.frame(minHeight: 44)
        }
        let settings = options.settings
        slider("Count", Double(settings.maxCount ?? 10), 1...50) { options.settings.maxCount = Int($0) }
        slider("Threshold", (settings.threshold ?? -0.01) * 100, -1...100,
               suffix: "%", automatic: settings.threshold == nil) { options.settings.threshold = $0 < 0 ? nil : $0 / 100 }
        slider("Before", settings.padBefore.seconds, 0...30, suffix: " s") { options.settings.padBefore = Time(seconds: $0) }
        slider("After", settings.padAfter.seconds, 0...30, suffix: " s") { options.settings.padAfter = Time(seconds: $0) }
        DisclosureGroup("What to look for", isExpanded: $showCues) {
            if model.project.mediaItem(clip.mediaID)?.kind == .video && options.region == nil {
                Toggle("Scan video for motion", isOn: $options.readPicture)
                Text("Reads the whole recording. Existing motion analysis is reused.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.transcript(of: clip.mediaID) != nil {
                TextField("Extra phrases, separated by commas", text: $phrases)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: phrases) { _, value in options.setPhrases(value) }
            } else {
                Text("Transcribe this file to include spoken phrases.").font(.caption)
            }
            ForEach(HighlightCue.allCases, id: \.self) { cue in
                if available(cue) {
                    slider(cue.title, options.weights[cue] * 100, 0...200, suffix: "%") {
                        options.weights[cue] = $0 / 100
                    }
                }
            }
            Button("Reset cues") { options.weights = .standard; phrases = "" }.frame(minHeight: 44)
        }.padding(.vertical, 8)
    }

    private func available(_ cue: HighlightCue) -> Bool {
        switch cue {
        case .region: return options.region != nil
        case .keywords: return model.transcript(of: clip.mediaID) != nil
        case .motion: return model.project.mediaItem(clip.mediaID)?.kind == .video
        default: return model.project.mediaItem(clip.mediaID)?.hasAudio == true
        }
    }

    private func slider(_ label: String, _ value: Double, _ range: ClosedRange<Double>, suffix: String = "",
                        automatic: Bool = false, change: @escaping (Double) -> Void) -> some View {
        let display = automatic ? "Auto" : "\(Int(value.rounded()))\(suffix)"
        return HStack {
            Text(label).frame(width: 82, alignment: .leading)
            Slider(value: Binding(get: { value }, set: change), in: range, step: 1)
                .accessibilityLabel(label).accessibilityValue(display)
            Text(display).monospacedDigit().frame(minWidth: 42, alignment: .trailing)
        }.frame(minHeight: 44)
    }

    @ViewBuilder private func results(_ result: HighlightReview) -> some View {
        let items = result.items.filter { !omitted.contains($0.peak) }
        let rate = model.project.settings.frameRate
        let valid = model.project.clip(clip.id) == clip
        Canvas { context, size in
            let step = size.width / CGFloat(max(1, result.bars.count))
            for (index, score) in result.bars.enumerated() {
                let height = max(1, CGFloat(score) * size.height)
                let rect = CGRect(x: CGFloat(index) * step, y: size.height - height,
                                  width: max(1, step - 1), height: height)
                context.fill(Path(rect), with: .color(Studio.sky))
            }
        }
        .frame(height: 44)
        .accessibilityLabel("Highlight scores in source order")
        if !valid {
            Text("This clip changed. Reopen Find highlights.")
        } else if result.items.isEmpty {
            Text("No highlights. Lower the threshold to try again.")
        } else {
            Picker("Sequence crossfade", selection: $fade) {
                Text("Cut").tag(0.0)
                Text("0.5 s").tag(0.5)
                Text("1 s").tag(1.0)
            }.pickerStyle(.segmented).frame(minHeight: 44)
            Menu {
                Button("Add markers") {
                    model.addHighlightMarkers(items, mediaID: clip.mediaID, clipID: clip.id)
                    close()
                }
                Button("Make subclips") {
                    model.makeHighlightSubclips(items, mediaID: clip.mediaID)
                    close()
                }
                Button("Assemble new sequence") {
                    model.assembleHighlights(items, mediaID: clip.mediaID, crossfade: Time(seconds: fade), open: true)
                    close()
                }
            } label: {
                Label("Use \(items.count) highlights", systemImage: "chevron.down")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.borderedProminent).disabled(items.isEmpty)
            ForEach(result.items, id: \.peak) { item in
                Divider()
                HStack {
                    let included = !omitted.contains(item.peak)
                    Button {
                        if included { omitted.insert(item.peak) } else { omitted.remove(item.peak) }
                    } label: {
                        Image(systemName: included ? "checkmark.circle.fill" : "circle")
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(included ? "Exclude highlight" : "Include highlight")
                    let time = HighlightReview.jump(item, clip: clip, rate: rate)
                    Button {
                        model.player.pause()
                        model.player.seek(to: time)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(rate.timecode(time)).monospacedDigit()
                            Text(item.summary).font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }.accessibilityHint("Jump to this moment on the timeline")
                    Text(item.score, format: .percent.precision(.fractionLength(0)))
                }
            }
        }
    }
}
