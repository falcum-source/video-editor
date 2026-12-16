import EditorCore
import SwiftUI

struct TimelineSoundReview: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var progress: AudioAnalysisProgress
    @Environment(\.dismiss) private var dismiss
    @State private var syncing = false
    @State private var adjusting = true
    @State private var settings = SilenceSettings()
    @State private var trackID: UUID?
    @State private var ranges: [TimeRange] = []
    @State private var included: Set<TimeRange> = []
    @State private var target: UUID?
    @State private var reference: UUID?
    @State private var match: AudioSyncResult?
    @State private var snapshot: Project?
    @State private var pauses: SilenceReview?
    @State private var applying: Task<Void, Never>?
    @State private var running = false
    @State private var notice: String?
    @State private var confirming = false
    @State private var playing: TimeRange?

    private var rate: FrameRate { model.project.settings.frameRate }
    private var timeSaved: Time { included.reduce(.zero) { $0 + $1.duration } }
    private var blocked: Bool { model.isDragging || running || progress.isRunning }
    private var sounds: [Clip] { model.project.tracks.flatMap(\.clips).filter {
        model.project.playsOwnSound($0) && !$0.isRemapped && !$0.playsAllAudioStreams
    } }
    private var references: [Clip] {
        guard let target, let clip = model.project.clip(target) else { return [] }
        let own = Set(model.project.linkedClips(of: target).map(\.id))
        return sounds.filter { !own.contains($0.id) && $0.speed == clip.speed }
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Picker("Sound tools", selection: $syncing) {
                    Text("Silences").tag(false)
                    Text("Sync by sound").tag(true)
                }
                .pickerStyle(.segmented)
                .disabled(blocked)
                Button { dismiss() } label: { Image(systemName: "xmark").frame(width: 44, height: 44) }
                    .accessibilityLabel("Close sound tools")
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    Group {
                        if syncing { syncOptions }
                        else if ranges.isEmpty { silenceOptions }
                        else {
                            DisclosureGroup(isExpanded: $adjusting) {
                                silenceOptions
                            } label: {
                                Text("Adjust detection").frame(minHeight: 44)
                            }
                        }
                    }.disabled(blocked)
                    if let notice { Text(notice).foregroundStyle(Studio.gold) }
                    if !syncing && !ranges.isEmpty { review.disabled(blocked) }
                }
            }
            if running {
                HStack {
                    ProgressView(progress.job?.title ?? "Analyzing…", value: progress.fraction)
                    Button("Cancel") {
                        if let applying { applying.cancel() }
                        else { progress.cancel() }
                    }.buttonStyle(StudioButton())
                }
            } else {
                actions
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 10)
        .font(.footnote.weight(.medium))
        .buttonStyle(.plain)
        .background(Studio.panel)
        .presentationBackground(Studio.panel)
        .presentationDetents([.height(450), .large])
        .preferredColorScheme(.dark)
        .onAppear {
            target = model.selection.flatMap { model.soundClip(of: $0)?.id }
            if !sounds.contains(where: { $0.id == target }) { target = sounds.first?.id }
            chooseReference()
        }
        .onChange(of: syncing) { _, _ in reset() }
        .onChange(of: settings) { _, _ in reset() }
        .onChange(of: trackID) { _, _ in reset() }
        .onChange(of: target) { _, _ in reset(); chooseReference() }
        .onChange(of: reference) { _, _ in reset() }
        .interactiveDismissDisabled(running)
        .onDisappear {
            applying?.cancel()
            if running && (progress.job == .sync || progress.job == .silence) { progress.cancel() }
            model.player.pause()
        }
        .task(id: playing) {
            guard let playing else { return }
            while !Task.isCancelled {
                if model.player.time >= playing.end + Time(seconds: 0.3) ||
                    model.player.time >= model.project.duration - rate.frame {
                    stop()
                    break
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        .confirmationDialog("Remove \(included.count) pauses (\(rate.timecode(timeSaved)))?", isPresented: $confirming,
                            titleVisibility: .visible) {
            Button("Remove and close gaps", role: .destructive) { apply() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This shortens all unlocked tracks, including video. Locked tracks stay in place.") }
    }

    private var silenceOptions: some View {
        Group {
            Picker("Listen to", selection: $trackID) {
                Text("All audible tracks").tag(nil as UUID?)
                ForEach(model.project.tracks.filter { track in
                    !model.project.mixPaths(for: track).isEmpty && track.clips.contains {
                        $0.isEnabled && !$0.muted && model.project.playsOwnSound($0)
                    }
                }) { track in Text(track.name).tag(Optional(track.id)) }
            }
            .pickerStyle(.menu).frame(minHeight: 44)
            .accessibilityIdentifier("silence.tracks")
            if let marks = model.markedRange {
                Text("In–Out · \(rate.timecode(marks.start)) – \(rate.timecode(marks.end))")
            } else {
                Text("Whole timeline · Cuts affect all unlocked tracks.")
            }
            slider("Threshold", value: $settings.threshold, in: SilenceSettings.thresholdRange, step: 1, unit: "dB")
            slider("Minimum pause", value: seconds($settings.minLength), in: 0.1...4, step: 0.1, unit: "s")
            slider("Keep on each side", value: seconds($settings.padding), in: 0...1, step: 0.05, unit: "s")
        }
    }

    private func seconds(_ time: Binding<Time>) -> Binding<Double> {
        Binding(get: { time.wrappedValue.seconds }, set: { time.wrappedValue = Time(seconds: $0) })
    }

    private func slider(_ label: String, value: Binding<Double>, in range: ClosedRange<Double>, step: Double,
                        unit: String) -> some View {
        VStack(spacing: 0) {
            LabeledContent(label, value: value.wrappedValue.formatted(.number.precision(.fractionLength(0...2))) + " " + unit)
            Slider(value: value, in: range, step: step).frame(minHeight: 44).accessibilityLabel(label)
        }
    }

    @ViewBuilder private var review: some View {
        HStack {
            Text("\(included.count) of \(ranges.count) · \(rate.timecode(timeSaved))")
            Spacer()
            Button(included.isEmpty ? "Select all" : "Clear") {
                included = included.isEmpty ? Set(ranges) : []
            }.frame(minWidth: 44, minHeight: 44)
        }
        ForEach(ranges, id: \.self) { range in
            HStack {
                Button {
                    if !included.insert(range).inserted { included.remove(range) }
                } label: {
                    HStack {
                        Image(systemName: included.contains(range) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(Studio.sky)
                        Text(rate.timecode(range.start)).monospacedDigit()
                        Spacer()
                        Text(range.duration.seconds.formatted(.number.precision(.fractionLength(2))) + " s")
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityValue(included.contains(range) ? "Remove" : "Keep")
                Button {
                    if playing == range { stop() }
                    else {
                        model.player.pause()
                        model.player.seek(to: max(.zero, range.start - Time(seconds: 0.3)))
                        playing = range
                        model.player.play()
                    }
                } label: {
                    Image(systemName: playing == range ? "stop.fill" : "play.fill").frame(width: 44, height: 44)
                }
                .accessibilityLabel(playing == range ? "Stop preview" : "Preview pause")
            }
            .padding(.leading, 8)
            .background(Studio.card, in: .rect(cornerRadius: 6))
        }
    }

    private func title(_ clip: Clip) -> String {
        let project = model.project
        let track = project.locate(clip.id).map { project.tracks[$0.track].name } ?? ""
        return "\(track) · \(project.mediaItem(clip.mediaID)?.name ?? "Clip") · \(rate.timecode(clip.start))"
    }

    private func chooseReference() {
        let best = target.flatMap { model.defaultSyncReference(for: $0)?.id }
        reference = references.first(where: { $0.id == best })?.id ?? references.first?.id
    }

    @ViewBuilder private var syncOptions: some View {
        if references.isEmpty {
            Text("Choose two unlinked recordings with the same speed. Use a single stream per clip.")
                .foregroundStyle(Studio.muted)
        }
        Picker("Move", selection: $target) {
            ForEach(sounds) { clip in Text(title(clip)).tag(Optional(clip.id)) }
        }
        .pickerStyle(.menu).frame(minHeight: 44)
        Picker("Keep fixed", selection: $reference) {
            ForEach(references) { clip in Text(title(clip)).tag(Optional(clip.id)) }
        }
        .pickerStyle(.menu).frame(minHeight: 44)
        Text("The moving clip’s linked picture and sound move together.")
            .foregroundStyle(Studio.muted)
        if let match, let start = proposedStart {
            Divider()
            LabeledContent("Confidence", value: match.confidence.formatted(.percent.precision(.fractionLength(0))))
            LabeledContent("New start", value: rate.timecode(max(.zero, start)))
            if match.confidence < AudioSyncResult.trustworthy {
                Text("The match is too weak to apply. Try another reference.").foregroundStyle(Studio.gold)
            } else if start < .zero {
                Text("The first \(rate.timecode(-start)) will be trimmed before the timeline starts.")
                    .foregroundStyle(Studio.gold)
            } else if let target, start == model.project.clip(target)?.start {
                Text("Already in sync.").foregroundStyle(Studio.mint)
            }
        }
    }

    private var proposedStart: Time? {
        guard let match, let target, let reference else { return nil }
        return try? model.project.syncedStart(of: target, to: reference, offset: match.offset)
    }

    private var canMove: Bool {
        guard let target, let start = proposedStart, let clip = model.project.clip(target), let match else { return false }
        return match.confidence >= AudioSyncResult.trustworthy && start != clip.start && start > -clip.duration
    }

    private var actions: some View {
        HStack {
            Button {
                run()
            } label: {
                Text(syncing ? "Find match" : "Find silences").frame(maxWidth: .infinity, minHeight: 44)
            }
            .accessibilityIdentifier("audio.review.scan")
            .disabled(syncing && (target == nil || reference == nil))
            if syncing && match != nil {
                Button { apply() } label: { Text("Sync clips").frame(maxWidth: .infinity, minHeight: 44) }
                    .disabled(!canMove)
            } else if !syncing && !ranges.isEmpty {
                Button { stop(); confirming = true } label: {
                    Text("Remove (\(included.count))").frame(maxWidth: .infinity, minHeight: 44)
                }
                .disabled(included.isEmpty)
            }
        }
        .buttonStyle(StudioButton(emphasized: true))
        .disabled(blocked)
    }

    private func stop() {
        model.player.pause()
        playing = nil
    }

    private func reset() {
        stop()
        match = nil
        snapshot = nil
        pauses = nil
        ranges = []
        included = []
        notice = nil
    }

    private func run() {
        guard !blocked else { return }
        reset()
        running = true
        let original = model.project
        Task { @MainActor in
            defer { running = false }
            if syncing, let reference, let target {
                match = await model.findSync(reference: reference, clips: [target])[target]
                if match == nil { notice = "No matching sound found." }
            } else {
                pauses = await model.reviewSilences(settings: settings, tracks: trackID.map { [$0] })
                ranges = pauses?.ranges ?? []
                included = Set(ranges)
                adjusting = ranges.isEmpty
                if ranges.isEmpty { notice = "No pauses found. Try adjusting the threshold." }
            }
            if progress.flag.isCancelled { reset(); return }
            if let message = model.message {
                notice = message
                model.message = nil
            }
            if syncing {
                guard original == model.project else { stale(); return }
                snapshot = original
            }
        }
    }

    private func stale() {
        reset()
        notice = "Timeline changed. Scan again."
    }

    private func apply() {
        stop()
        guard !blocked else { return }
        if syncing {
            guard let target, let reference, let match, canMove, let snapshot, snapshot == model.project else {
                stale()
                return
            }
            finish(model.applyReviewedSync(match, clip: target, reference: reference, snapshot: snapshot))
        } else if let pauses {
            running = true
            applying = Task { @MainActor in
                defer { running = false; applying = nil }
                let changed = await model.applyReviewedSilences(pauses, selected: included)
                guard !Task.isCancelled, !progress.flag.isCancelled else { return }
                if !changed { reset() }
                finish(changed)
            }
        }
    }

    private func finish(_ changed: Bool) {
        if changed { dismiss() }
        else {
            notice = model.message ?? "Check for locked tracks or overlapping clips."
            model.message = nil
        }
    }
}
