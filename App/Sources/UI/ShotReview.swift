import EditorCore
import SwiftUI

/// Reviews the entire recording, including material beyond the selected clip's trims.
struct ShotReview: View {
    @ObservedObject var model: EditorModel
    let item: MediaItem
    @ObservedObject var progress: AnalysisProgress
    @Environment(\.dismiss) private var dismiss
    @State private var settings = SceneDetectionSettings.standard
    @State private var measured: SceneDetectionSettings?
    @State private var shots: [EditorCore.TimeRange] = []
    @State private var selected = Set<EditorCore.TimeRange>()
    @State private var preview: EditorCore.TimeRange?
    @State private var job: Task<Void, Never>?
    @State private var failure: String?

    private var current: Bool { model.project.mediaItem(item.id) == item }
    private var ready: Bool {
        guard current, job == nil, !model.isDragging, !progress.isRunning else { return false }
        return measured == nil || (settings == measured && selected.count >= 2)
    }

    var body: some View {
        ClipToolPanel(title: "Source shots", action: measured == nil ? "Find shots" : "Make subclips",
                      enabled: ready, height: measured == nil ? 338 : 510, anchored: true, apply: run) {
            Text(item.name).bold().lineLimit(1)
            if job != nil {
                ProgressView("Finding shots", value: progress.fraction)
                Button("Stop", action: stop).frame(minWidth: 44, minHeight: 44)
            } else if !current {
                Text("The file changed. Reopen source shots.")
            } else {
                if measured == nil {
                    Text("Scan the whole recording, including trimmed footage. Choose shots to save in a new bin without cutting the timeline.")
                }
                tuning
                if measured != nil {
                    if settings != measured {
                        ProgressView("Updating shots")
                    } else {
                        review
                    }
                }
                if let failure { Text(failure).foregroundStyle(Studio.gold) }
            }
        }
        .onDisappear(perform: stop)
        .task(id: settings) {
            guard measured != nil, settings != measured else { return }
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard current else { return }
            if let updated = model.sceneShots(inMedia: item.id, settings: settings) {
                display(updated)
            } else {
                measured = nil
                failure = "The saved analysis is unavailable. Find shots again."
            }
        }
    }

    private var tuning: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Sensitivity")
                Slider(value: $settings.sensitivity, in: 0...1, step: 0.01)
                    .accessibilityLabel("Shot sensitivity")
                    .frame(minHeight: 44)
                Text(settings.sensitivity.formatted(.percent)).monospacedDigit()
            }
            DisclosureGroup {
                HStack {
                    Text("Shortest shot")
                    Slider(value: Binding(get: { settings.minimumShot.seconds },
                                          set: { settings.minimumShot = Time(seconds: $0) }),
                           in: SceneDetectionSettings.minimumShotRange, step: 0.1)
                        .accessibilityLabel("Shortest shot")
                        .frame(minHeight: 44)
                    Text(settings.minimumShot.seconds.formatted(.number.precision(.fractionLength(1))) + " s")
                        .monospacedDigit()
                }
                Toggle("Ignore flashes", isOn: $settings.suppressFlashes).frame(minHeight: 44)
            } label: {
                Text("Detection options").frame(minHeight: 44)
            }
        }
    }

    @ViewBuilder private var review: some View {
        if shots.count == 1 {
            Text("One continuous shot. Try higher sensitivity or mark its source range.")
                .accessibilityIdentifier("shots.single")
        } else if shots.isEmpty {
            Text("No shots found.")
        } else {
            HStack {
                Text("\(selected.count) of \(shots.count) selected").monospacedDigit()
                Spacer()
                let all = selected.count == shots.count
                Button(all ? "Clear all" : "Select all") { selected = all ? [] : Set(shots) }
                    .foregroundStyle(Studio.sky).frame(minHeight: 44)
            }
            Text(selected.count < 2 ? "Select at least two shots." : "New bin · \(EditorModel.shotBinName(item.name))")
                .lineLimit(1).foregroundStyle(Studio.muted)
        }
        ForEach(shots.indices, id: \.self) { index in
            let shot = shots[index]
            let rate = model.project.settings.frameRate
            HStack(spacing: 6) {
                if shots.count > 1 {
                    Button {
                        if !selected.insert(shot).inserted { selected.remove(shot) }
                    } label: {
                        Image(systemName: selected.contains(shot) ? "checkmark.square.fill" : "square")
                            .foregroundStyle(Studio.sky)
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Include shot \(index + 1)")
                    .accessibilityValue(selected.contains(shot) ? "On" : "Off")
                }
                Button {
                    preview = preview == shot ? nil : shot
                } label: {
                    HStack {
                        VStack(alignment: .leading) {
                            Text("Shot \(index + 1)")
                            Text("\(rate.timecode(shot.start)) – \(rate.timecode(shot.end))")
                                .font(.caption.monospacedDigit()).foregroundStyle(Studio.muted)
                        }
                        Spacer()
                        Image(systemName: preview == shot ? "chevron.up" : "chevron.down")
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Preview shot \(index + 1)")
                .accessibilityValue(rate.timecode(shot.start))
            }
            .background(Studio.card, in: .rect(cornerRadius: 6))
            if preview == shot {
                ShotFrame(model: model, item: item, shot: shot).id(shot)
                Button("Mark source in and out") {
                    guard current, !model.isDragging else { return }
                    if model.markShot(shot, of: item.id) { dismiss() }
                    else { failure = "Couldn’t mark that range." }
                }
                .foregroundStyle(Studio.sky)
                .frame(minHeight: 44)
            }
        }
    }

    private func display(_ updated: [EditorCore.TimeRange]) {
        // Never reselect an excluded shot silently when sensitivity changes the boundaries.
        if measured == nil || selected.count == shots.count {
            selected = Set(updated)
        } else {
            selected.formIntersection(updated)
        }
        if let preview, !updated.contains(preview) { self.preview = nil }
        shots = updated
        measured = settings
        failure = nil
    }

    private func run() {
        guard ready else { return }
        if measured != nil {
            if model.makeShotSubclips(of: item.id, shots: shots.filter(selected.contains)) != nil { dismiss() }
            else { failure = model.message }
            return
        }
        failure = nil
        job = Task { @MainActor in
            guard !Task.isCancelled else { return }
            let found = await model.detectScenes(inMedia: item.id, settings: settings)
            guard !Task.isCancelled else { return }
            job = nil
            if let found { display(found) }
            else if !progress.isCancelled { failure = model.message ?? "Couldn’t read this file." }
        }
    }

    private func stop() {
        guard let job else { return }
        job.cancel()
        if progress.kind == .scenes, progress.clipID == item.id { model.cancelAnalysis() }
        self.job = nil
    }
}

private struct ShotFrame: View {
    let model: EditorModel
    let item: MediaItem
    let shot: EditorCore.TimeRange
    @State private var image: UIImage?
    @State private var loaded = false

    var body: some View {
        Group {
            if let image { Image(uiImage: image).resizable().scaledToFit() }
            else if loaded { Text("Frame unavailable") }
            else { ProgressView() }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 130)
        .task {
            let media = Clip(mediaID: item.id, start: .zero, duration: item.duration)
            let middle = shot.start + shot.duration.scaled(by: 0.5)
            let result = await model.trackingFrame(of: media, at: middle)
            guard !Task.isCancelled else { return }
            image = result
            loaded = true
        }
    }
}
