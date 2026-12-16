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
    @Environment(\.locale) private var locale
    @FocusState private var editingDuration: Bool
    @State private var end: MusicRemixEnd? = .videoEnd
    @State private var length = "30"
    @State private var settings = MusicRemixSettings()
    @State private var advanced = false
    @State private var reference = 0
    @State private var task: Task<Void, Never>?
    @State private var issue: String?
    @State private var running = false

    private var target: MusicRemixTarget? {
        if let end { return model.remixTarget(end) }
        return MusicLengthInput.target(length, locale: locale)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                options.disabled(running)
                if running {
                    ProgressView("Remixing the music", value: progress.fraction)
                    Button {
                        task?.cancel()
                        if progress.job == .remix { model.cancelAudioAnalysis() }
                    } label: {
                        Text("Cancel").frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                    }
                } else {
                    proposal
                }
            }
            .font(.footnote)
            .padding(12)
        }
        .background(Studio.panel)
        .scrollDismissesKeyboard(.interactively)
        .scrollBounceBehavior(.basedOnSize)
        .accessibilityIdentifier("remix.panel")
        .onChange(of: target) { _, _ in issue = nil }
        .onChange(of: settings) { _, _ in issue = nil }
        .onChange(of: reference) { _, _ in issue = nil }
        .onDisappear { task?.cancel() }
        .navigationTitle("Remix to length")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .navigationBarBackButtonHidden(running)
        .interactiveDismissDisabled(running)
    }

    @ViewBuilder private var options: some View {
        let streams = model.audioStreams(of: clip.mediaID)
        if streams.count > 1 {
            if clip.playsAllAudioStreams {
                Menu {
                    Picker("Find beats in", selection: $reference) {
                        ForEach(streams, id: \.index) { Text($0.label).tag($0.index) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    choice("Find beats in", streams.first { $0.index == reference }?.label ?? "Choose a track")
                }
                .accessibilityIdentifier("remix.reference")
                Text("All tracks will play together.").foregroundStyle(Studio.muted)
            } else if let stream = streams.first(where: { $0.index == clip.audioStreamIndex }) {
                Label(stream.label, systemImage: "music.note").fixedSize(horizontal: false, vertical: true)
            }
        }
        Menu {
            Picker("End at", selection: $end) {
                ForEach(MusicRemixEnd.allCases) { Text($0.title).tag(Optional($0)) }
                Text("Duration").tag(nil as MusicRemixEnd?)
            }
            .pickerStyle(.inline)
        } label: {
            choice("End at", end?.title ?? "Duration")
        }
        .accessibilityIdentifier("remix.end")
        if end == nil {
            HStack(spacing: 4) {
                TextField("Seconds", text: $length)
                    .focused($editingDuration)
                    .keyboardType(.decimalPad)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 44)
                    .background(Studio.canvas)
                    .accessibilityLabel("Duration in seconds")
                    .accessibilityIdentifier("remix.seconds")
                Text("s").foregroundStyle(Studio.muted).accessibilityHidden(true)
                if editingDuration {
                    Button { editingDuration = false } label: {
                        Image(systemName: "checkmark").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Done editing duration")
                }
            }
        }
        Menu {
            Picker("Crossfade", selection: $settings.crossfade) {
                ForEach(MusicRemixCrossfade.allCases, id: \.self) { Text(fadeTitle($0)).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            choice("Crossfade", fadeTitle(settings.crossfade))
        }
        .accessibilityIdentifier("remix.fade")
        Button { advanced.toggle() } label: {
            Label("Intro and ending", systemImage: advanced ? "chevron.down" : "chevron.right")
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .foregroundStyle(Studio.sky).contentShape(Rectangle())
        }
        .accessibilityValue(advanced ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("remix.bars")
        if advanced {
            bars("intro", $settings.keepIntroBars)
            bars("ending", $settings.keepOutroBars)
            Text("For short songs, try fewer bars or a longer recording with a steady beat.")
                .foregroundStyle(Studio.muted)
        }
    }

    private func choice(_ label: String, _ value: String) -> some View {
        let selection = HStack(spacing: 6) {
            Text(value).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            Image(systemName: "chevron.up.chevron.down").font(.caption)
        }
        .foregroundStyle(Studio.sky)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { Text(label); Spacer(minLength: 0); selection }
            VStack(alignment: .leading, spacing: 3) { Text(label); selection }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(Studio.card)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }

    private func fadeTitle(_ fade: MusicRemixCrossfade) -> String {
        switch fade {
        case .none: return "No fade"
        case .short: return "Short"
        case .beat: return "One beat"
        }
    }

    private func bars(_ section: String, _ count: Binding<Int>) -> some View {
        let title = "Keep \(section)"
        let value = count.wrappedValue
        let reading = "\(value) " + (value == 1 ? "bar" : "bars")
        let controls = HStack(spacing: 4) {
            Button { count.wrappedValue -= 1 } label: {
                Image(systemName: "minus").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Decrease \(section) bars")
            .accessibilityValue(reading)
            .disabled(value == 0)
            Text(reading).monospacedDigit()
            Button { count.wrappedValue += 1 } label: {
                Image(systemName: "plus").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Increase \(section) bars")
            .accessibilityValue(reading)
            .disabled(value == 16)
        }
        return ViewThatFits(in: .horizontal) {
            HStack { Text(title); Spacer(minLength: 0); controls }
            VStack(alignment: .leading, spacing: 0) { Text(title); controls }
        }
    }

    @ViewBuilder private var proposal: some View {
        let track = clip.playsAllAudioStreams ? reference : clip.audioStreamIndex
        let request = target.map { target in
            Result { try RemixRequest(model.project, clipID: clip.id, target: target, reference: track) }
        }
        switch request {
        case .success(let request):
            let source = request.source
            let original = seconds(source.end - source.start)
            let proposed = seconds(request.range.duration)
            Text("Current \(original) s  →  Target \(proposed) s")
                .monospacedDigit().fontWeight(.semibold)
                .accessibilityLabel("Current length \(original) seconds. Target length \(proposed) seconds.")
                .accessibilityIdentifier("remix.lengths")
            if end == .marks { Text("The music will move to the In mark.").foregroundStyle(Studio.gold) }
            Text(source.isRemix
                 ? "Remix uses the whole recording and replaces this group. Undo restores the previous mix. Redo brings the remix back."
                 : "Remix uses the whole recording and replaces this clip with grouped cuts. Undo restores the clip. Redo brings the remix back.")
                .foregroundStyle(Studio.muted).fixedSize(horizontal: false, vertical: true)
            if let issue { guidance(issue) }
            Button { run(request) } label: {
                Label("Remix to \(proposed) s", systemImage: "music.note")
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(Studio.sky.opacity(0.16))
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("remix.apply")
            .disabled(progress.isRunning)
        case .failure(let error) where (error as? MusicRemixError) != .noTarget:
            guidance(EditorModel.describeRemix(error))
        default:
            guidance(MusicLengthInput.missingRange(for: target, rate: model.project.settings.frameRate, locale: locale))
        }
    }

    private func seconds(_ time: Time) -> String {
        time.seconds.formatted(.number.locale(locale).precision(.fractionLength(0...3)))
    }

    private func guidance(_ message: String) -> some View {
        Text(message).foregroundStyle(Studio.gold)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("remix.guidance")
    }

    private func run(_ request: RemixRequest) {
        guard !running, !progress.isRunning else { return }
        editingDuration = false
        running = true
        issue = nil
        let path = model.timelinePath
        let selected = model.selection
        let options = settings
        task = Task { @MainActor in
            defer { running = false; task = nil }
            guard !Task.isCancelled, model.timelinePath == path, model.selection == selected,
                  model.project.clip(clip.id) == clip, model.project.mediaItem(clip.mediaID) == request.item,
                  request.isCurrent(model.project) else {
                if !Task.isCancelled { issue = RemixRequest.Failure.changed.message }
                return
            }
            let plan = await model.remixMusic(clipID: clip.id, to: request.target, reference: request.stream,
                                              settings: options)
            guard !Task.isCancelled else { return }
            guard plan != nil else {
                // The engine reports a failed plan through its message. Keep
                // the specific cause visible and offer another way forward.
                issue = model.message
                if issue == EditorModel.describeRemix(MusicRemixError.tooShort) {
                    advanced = true
                } else if issue == EditorModel.describeRemix(MusicRemixError.noBeat) {
                    issue = "No steady beat was found. Try a recording with several bars of steady music."
                }
                return
            }
            close()
        }
    }
}

struct HighlightPanel: View {
    @ObservedObject var model: EditorModel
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
    @State private var prepared = false

    private struct Request: Equatable {
        let options: HighlightOptions
        let scanID: UUID
    }
    @State private var scan: Task<Void, Never>?
    @State private var applying: Task<Void, Never>?
    private enum Destination { case markers, subclips, sequence }
    private struct PickRequest {
        let destination: Destination
        let result: HighlightReview
        let excluded: Set<Time>
        let options: HighlightOptions
        let fade: Double
    }
    private struct OriginalDecision {
        let request: PickRequest
        let review: HighlightOriginalReview
    }
    @State private var confirmOriginal: OriginalDecision?
    @State private var context: HighlightContext?
    @State private var identity: MediaFileIdentity?
    @State private var ranking: HighlightRanking?
    @State private var error: String?
    private var running: Bool { scan != nil }
    private var current: Bool {
        guard let context, let identity, context.clip == clip, model.acceptsHighlights(context),
              model.library.entry(clip.mediaID)?.fileIdentity == identity else { return false }
        return true
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 6) {
                controls.disabled(running || applying != nil)
                if let error { Text(error).foregroundStyle(.orange) }
                if running {
                    ProgressView(progress.phase?.title ?? "Reading clip", value: progress.fraction)
                    Button("Cancel") { scan?.cancel() }.frame(minHeight: 44)
                } else if signals != nil {
                    if let review {
                        results(review).disabled(scored != options)
                    } else { ProgressView("Ranking moments") }
                } else {
                    let rate = model.project.settings.frameRate
                    Text("Scans the whole recording. Picks only in source \(rate.timecode(clip.sourceRange.start))–\(rate.timecode(clip.sourceRange.end)).")
                        .font(.caption).foregroundStyle(.secondary)
                    Button { analyse() } label: {
                        Text("Analyse clip").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent).disabled(progress.isRunning)
                }
            }
            .font(.subheadline)
            .padding(14)
        }
        .navigationTitle("Find highlights")
        .confirmationDialog("Use the unedited recording?", isPresented: Binding(
            get: { confirmOriginal != nil }, set: { if !$0 { confirmOriginal = nil } }
        ), titleVisibility: .visible, presenting: confirmOriginal) { decision in
            Button("Use original recording", role: .destructive) { confirm(decision) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This recording has censored sound or tracked masks. New subclips and sequences can reveal the original sound or picture. Add markers to keep the current edit.")
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .navigationBarBackButtonHidden(running)
        .interactiveDismissDisabled(running)
        .onAppear {
            guard !prepared else { return }
            prepared = true
            if let item = model.project.mediaItem(clip.mediaID), item.kind == .video && !item.hasAudio {
                options.readPicture = true
            }
        }
        .onDisappear {
            scan?.cancel()
            applying?.cancel()
        }
        .onChange(of: options) { previous, next in
            if previous.region != next.region || previous.voiceStream != next.voiceStream ||
                previous.readPicture != next.readPicture {
                signals = nil
                ranking = nil
                review = nil
                context = nil
                omitted.removeAll()
                scored = nil
            }
        }
        .task(id: Request(options: options, scanID: scanID)) {
            guard let signals, let context else { return }
            let settings = options
            let cached = ranking.flatMap { $0.matches(settings) ? $0 : nil }
            if cached == nil && ranking != nil { try? await Task.sleep(for: .milliseconds(120)) }
            guard !Task.isCancelled else { return }
            let resultPair = await Task.detached(priority: .userInitiated) {
                let next = cached ?? HighlightRanking(signals, words: context.transcript?.words ?? [], options: settings)
                return (next, HighlightReview(ranking: next, settings: settings.settings,
                                              range: context.clip.sourceRange, rate: context.rate))
            }.value
            guard !Task.isCancelled else { return }
            let (next, result) = resultPair
            ranking = next
            omitted.formIntersection(result.items.map(\.peak))
            review = result
            scored = settings
        }
    }

    private func analyse() {
        guard !running, !progress.isRunning, let snapshot = model.highlightContext(clip) else { return }
        error = nil
        review = nil
        ranking = nil
        scored = nil
        model.player.pause()
        var settings = options
        if settings.voiceStream == nil { settings.voiceStream = model.suggestedHighlightVoice(for: clip) }
        scan = Task { @MainActor in
            defer { scan = nil }
            guard !Task.isCancelled,
                  let found = await model.highlightSignals(of: clip.mediaID, options: settings) else {
                if !Task.isCancelled {
                    error = model.message ?? "Couldn’t read this recording."
                    model.message = nil
                }
                return
            }
            guard !Task.isCancelled else { return }
            context = snapshot
            identity = model.library.entry(clip.mediaID)?.fileIdentity
            signals = found
            scanID = UUID()
        }
    }

    private func accepts(_ request: PickRequest) -> Bool {
        current && model.selection == clip.id && request.excluded == omitted && review?.id == request.result.id
            && scored == options && request.options == options && request.fade == fade
    }

    private func confirm(_ decision: OriginalDecision) {
        guard applying == nil else { return }
        applying = Task { @MainActor in
            defer { applying = nil }
            let made = await model.confirmHighlightOriginal(decision.review) { accepts(decision.request) }
            if made { close() }
            else if !Task.isCancelled { error = "The recording or picks changed. Review them again." }
        }
    }

    private func apply(_ request: PickRequest) {
        guard applying == nil, let entry = model.library.entry(clip.mediaID) else { return }
        applying = Task { @MainActor in
            defer { applying = nil }
            if context?.transcript != nil {
                do { try await model.transcripts.checkForAudition(clip.mediaID) }
                catch {
                    if !Task.isCancelled { error = "The saved words changed or could not be checked. Reopen the project." }
                    return
                }
            }
            let file = await MediaFileIdentity.read(entry.asset.url)
            guard !Task.isCancelled else { return }
            guard file == identity, accepts(request) else {
                error = "The clip or picks changed. Review them again."
                return
            }
            let picks = request.result.items.filter { !request.excluded.contains($0.peak) }
            if request.destination != .markers, model.highlightSourceNeedsReview(clip.mediaID) {
                let destination: HighlightOriginalReview.Destination = request.destination == .sequence
                    ? .sequence(crossfade: Time(seconds: request.fade)) : .subclips
                guard let context, let review = model.reviewHighlightOriginal(picks, in: context, destination: destination) else {
                    error = "The clip or picks changed. Review them again."
                    return
                }
                confirmOriginal = OriginalDecision(request: request, review: review)
                return
            }
            switch request.destination {
            case .markers:
                model.addHighlightMarkers(picks, mediaID: clip.mediaID, clipID: clip.id)
            case .subclips:
                model.makeHighlightSubclips(picks, mediaID: clip.mediaID)
            case .sequence:
                model.assembleHighlights(picks, mediaID: clip.mediaID, crossfade: Time(seconds: request.fade), open: true)
            }
            close()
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
            let auto = model.suggestedHighlightVoice(for: clip)
            let suggestion = streams.first { $0.index == auto }?.label ?? "Last track"
            let chosen = streams.first { $0.index == options.voiceStream }?.label ?? "Auto · " + suggestion
            Menu {
                Picker("Voice track", selection: $options.voiceStream) {
                    Text("Auto · " + suggestion).tag(nil as Int?)
                    ForEach(streams, id: \.index) { stream in
                        Text(stream.label).tag(Optional(stream.index))
                    }
                }.pickerStyle(.inline)
            } label: {
                HStack {
                    Text("Voice track").foregroundStyle(.primary)
                    Spacer(minLength: 4)
                    Text(chosen).multilineTextAlignment(.trailing)
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
                .frame(minHeight: 46).contentShape(Rectangle())
            }
            .accessibilityLabel("Voice track")
            .accessibilityValue(chosen)
            if let item = model.project.mediaItem(clip.mediaID),
               let route = HighlightRoute(item: item, count: streams.count, requested: options.voiceStream ?? auto) {
                Text("Action uses track \(route.action + 1). Voice track affects scoring only.")
                    .font(.caption).foregroundStyle(.secondary)
            }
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
                Text(HighlightRoute.phraseSource(model.transcripts.sourceStreams(clip.mediaID), count: streams.count))
                    .font(.caption).foregroundStyle(.secondary)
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
        let valid = current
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
            if clip.reversed || clip.speed != 1 || clip.speedRamp != nil || model.audioStreams(of: clip.mediaID).count > 1 {
                Text("Tap a moment to jump in this edit. Subclips and sequences use the original recording in source order, including its audio tracks.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("Sequence crossfade", selection: $fade) {
                Text("Cut").tag(0.0)
                Text("0.5 s").tag(0.5)
                Text("1 s").tag(1.0)
            }.pickerStyle(.segmented).frame(minHeight: 44)
            let request = { (destination: Destination) in
                PickRequest(destination: destination, result: result, excluded: omitted, options: options, fade: fade)
            }
            let markers = request(.markers), subclips = request(.subclips), sequence = request(.sequence)
            Menu {
                Button("Add markers") { apply(markers) }
                Button("Make subclips") { apply(subclips) }
                Button("Assemble new sequence") { apply(sequence) }
            } label: {
                Label("Use \(items.count) highlights", systemImage: "chevron.down")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.borderedProminent).disabled(items.isEmpty || applying != nil)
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
                        guard current, review?.id == result.id else { return }
                        model.player.pause()
                        model.player.seek(to: time)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(rate.timecode(time)).monospacedDigit()
                            Text("\(item.range.duration.seconds, specifier: "%.1f") s of source")
                                .font(.caption).foregroundStyle(.secondary)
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
