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
    let model: EditorModel
    let clip: Clip
    @ObservedObject var progress: AudioAnalysisProgress
    let close: () -> Void
    @State private var end: MusicRemixEnd? = .videoEnd
    @State private var length = "30"
    @State private var fade = MusicRemixCrossfade.short
    @State private var running = false

    private var target: MusicRemixTarget? {
        if let end { return model.remixTarget(end) }
        guard let seconds = try? Double(length, format: .number), seconds > 0, seconds <= 86400 else { return nil }
        return .duration(Time(seconds: seconds))
    }

    var body: some View {
        let range = target.flatMap { try? model.project.musicRemixRange(of: clip.id, target: $0) }
        ScrollView {
            VStack(spacing: 8) {
                Picker("End at", selection: $end) {
                    ForEach(MusicRemixEnd.allCases) { Text($0.title).tag(Optional($0)) }
                    Text("Duration").tag(nil as MusicRemixEnd?)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .accessibilityLabel("End at")
                .frame(minHeight: 44)
                .accessibilityIdentifier("remix.end")
                if end == nil {
                    TextField("Seconds", text: $length)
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
                Text("Remix replaces the music with grouped cuts. Keyframes won’t carry over.")
                    .font(.footnote).foregroundStyle(.secondary)
                if running {
                    ProgressView("Remixing the music", value: progress.fraction)
                    Button("Cancel") { model.cancelAudioAnalysis() }.frame(minHeight: 44)
                } else if let range, let target {
                    Button {
                        running = true
                        let settings = MusicRemixSettings(crossfade: fade)
                        Task { @MainActor in
                            let plan = await model.remixMusic(clipID: clip.id, to: target, settings: settings)
                            running = false
                            if let plan, plan.withinTolerance {
                                let count = plan.jumps.count
                                let duration = plan.duration.seconds.formatted(.number.precision(.fractionLength(1)))
                                model.message = "Remixed to \(duration) s (\(count) \(count == 1 ? "join" : "joins"))."
                            }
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
    @State private var found: [Highlight]?
    @State private var running = false

    var body: some View {
        ScrollView {
            VStack(spacing: 6) {
                controls.disabled(running)
                if running {
                    ProgressView(progress.phase?.title ?? "Reading clip", value: progress.fraction)
                    Button("Cancel") { model.cancelHighlights() }.frame(minHeight: 44)
                } else if let found {
                    results(found)
                } else {
                    Button {
                        running = true
                        Task { @MainActor in
                            found = await model.findHighlights(inClip: clip.id, options: options)
                            running = false
                            if found == nil, model.message != nil { close() }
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
            guard found != nil else { return }
            if previous.region != next.region {
                found = nil
            } else {
                found = model.highlights(inMedia: clip.mediaID, options: next, within: clip.sourceRange)
            }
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
        let settings = options.settings
        slider("Count", Double(settings.maxCount ?? 10), 1...50) { options.settings.maxCount = Int($0) }
        slider("Threshold", (settings.threshold ?? -0.01) * 100, -1...100,
               suffix: "%", automatic: settings.threshold == nil) { options.settings.threshold = $0 < 0 ? nil : $0 / 100 }
        slider("Before", settings.padBefore.seconds, 0...30, suffix: " s") { options.settings.padBefore = Time(seconds: $0) }
        slider("After", settings.padAfter.seconds, 0...30, suffix: " s") { options.settings.padAfter = Time(seconds: $0) }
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

    @ViewBuilder private func results(_ items: [Highlight]) -> some View {
        if items.isEmpty {
            Text("No highlights. Lower the threshold to try again.")
        } else {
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
                    model.assembleHighlights(items, mediaID: clip.mediaID, open: true)
                    close()
                }
            } label: {
                Label("Use \(items.count) highlights", systemImage: "chevron.down")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.borderedProminent)
            ForEach(items.indices, id: \.self) { i in
                Divider()
                HStack {
                    Text("\(items[i].range.start.seconds, specifier: "%.1f") s").monospacedDigit()
                    Text(items[i].summary).foregroundStyle(.secondary)
                    Spacer()
                    Text(items[i].score, format: .percent.precision(.fractionLength(0)))
                }
            }
        }
    }
}
