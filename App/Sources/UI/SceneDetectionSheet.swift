import EditorCore
import SwiftUI

struct SceneDetectionButton: View {
    let model: EditorModel
    let clip: Clip
    @State private var input: Clip?

    var body: some View {
        if !clip.freeze, model.project.mediaItem(clip.mediaID)?.kind == .video,
           let location = model.project.locate(clip.id), model.project.tracks[location.track].kind == .video {
            Button {
                model.player.pause()
                input = clip
            } label: {
                Label("Scene edit detection", systemImage: "rectangle.split.3x1")
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
            .background(Color.accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 5))
            .sheet(item: $input) { source in
                SceneDetectionSheet(model: model, clip: source, progress: model.analysis)
            }
        }
    }
}

private struct SceneDetectionSheet: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    @ObservedObject var progress: AnalysisProgress
    @Environment(\.dismiss) private var dismiss
    @State private var settings = SceneDetectionSettings.standard
    @State private var measured: SceneDetectionSettings?
    @State private var cuts: [EditorCore.Time]?
    @State private var split = true
    @State private var markers = false
    @State private var busy = false

    private var ownsAnalysis: Bool {
        busy && progress.kind == .scenes && progress.clipID == clip.id
    }

    private var splitLocked: Bool {
        guard clip.linkID != nil else { return false }
        return model.linkedClips(of: clip.id).contains { member in
            guard let at = model.project.locate(member.id) else { return true }
            return model.project.tracks[at.track].locked
        }
    }

    private var canRun: Bool {
        guard !busy, !progress.isRunning, !model.isDragging else { return false }
        guard let cuts else { return true }
        return !cuts.isEmpty && measured == settings && (split || markers) && !(split && splitLocked)
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("Scene edit detection").font(.headline)
                Spacer()
                Button { dismiss() } label: {
                    Text("Close").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .disabled(busy)
                .accessibilityLabel("Close scene detection")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(model.project.mediaItem(clip.mediaID)?.name ?? "Video").lineLimit(1).bold()
                    if let cuts {
                        preview(cuts)
                    } else {
                        Text("Find hard cuts in this clip. Fades and dissolves are skipped.")
                            .foregroundStyle(.secondary)
                    }
                    detectionControls
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Cut at each scene change", isOn: $split).frame(minHeight: 44)
                        Toggle("Add markers", isOn: $markers).frame(minHeight: 44)
                        if split && splitLocked {
                            Text("Unlock all linked tracks or choose markers only.")
                        } else if split {
                            Text("Linked clips will also be cut. Undo restores them together.")
                        } else if !markers {
                            Text("Choose at least one action to apply.")
                        }
                    }
                    .padding(12)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                }
                .disabled(busy)
            }
            if busy {
                HStack {
                    ProgressView("Finding scene changes", value: progress.fraction)
                    Button(action: cancel) {
                        Text("Cancel").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .disabled(!ownsAnalysis)
                }
            } else if progress.isRunning {
                Text("Wait for the current analysis to finish.")
            } else if model.project.clip(clip.id) != clip {
                Text("The clip has changed. Close and reopen scene detection.")
            } else {
                Button(action: run) {
                    Text(cuts == nil ? "Analyse" : "Apply")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 5))
                        .foregroundStyle(.black)
                }
                .disabled(!canRun)
                .opacity(canRun ? 1 : 0.45)
            }
        }
        .font(.subheadline.monospacedDigit())
        .padding(16)
        .background(Color(red: 0.11, green: 0.12, blue: 0.15))
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(busy)
        .onDisappear(perform: cancel)
        .task(id: settings) {
            // Coalesce slider changes before asking for a new pass over the cached signal.
            guard cuts != nil else { return }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            refresh()
        }
    }

    private var detectionControls: some View {
        VStack(spacing: 0) {
            LabeledContent("Sensitivity", value: settings.sensitivity.formatted(.percent))
            Slider(value: $settings.sensitivity, in: 0...1, step: 0.01)
                .accessibilityLabel("Sensitivity").frame(minHeight: 44)
            let seconds = settings.minimumShot.seconds.formatted(.number.precision(.fractionLength(1))) + " s"
            LabeledContent("Shortest shot", value: seconds)
            Slider(value: Binding(get: { settings.minimumShot.seconds },
                                  set: { settings.minimumShot = EditorCore.Time(seconds: $0) }),
                   in: SceneDetectionSettings.minimumShotRange, step: 0.1)
                .accessibilityLabel("Shortest shot").accessibilityValue(seconds).frame(minHeight: 44)
            Toggle("Ignore flashes", isOn: $settings.suppressFlashes).frame(minHeight: 44)
        }
        .padding(12)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
    }

    private func preview(_ cuts: [EditorCore.Time]) -> some View {
        let rate = model.project.settings.frameRate
        return VStack(alignment: .leading, spacing: 4) {
            Text(cuts.isEmpty ? "No scene changes found" : "\(cuts.count) \(cuts.count == 1 ? "cut" : "cuts") found")
            Canvas { context, size in
                var ticks = Path()
                for time in cuts {
                    let x = size.width * CGFloat((time - clip.start).flicks) / CGFloat(max(1, clip.duration.flicks))
                    ticks.move(to: CGPoint(x: x, y: 0))
                    ticks.addLine(to: CGPoint(x: x, y: size.height))
                }
                context.stroke(ticks, with: .color(.orange), lineWidth: 2)
            }
            .frame(height: 28).background(Color.accentColor.opacity(0.3)).accessibilityHidden(true)
            HStack {
                Text(rate.timecode(clip.start))
                Spacer()
                Text(rate.timecode(clip.end))
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private func refresh() {
        cuts = model.sceneCuts(in: clip.id, settings: settings)
        measured = settings
    }

    private func run() {
        guard canRun, model.project.clip(clip.id) == clip else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            if cuts == nil {
                if await model.analyseScenes(in: clip.id) {
                    refresh()
                }
            } else if await model.detectScenes(in: clip.id, settings: settings, split: split, markers: markers) {
                dismiss()
                return
            }
            // The editor presents engine errors once the sheet is out of the way.
            if model.message != nil { dismiss() }
        }
    }

    private func cancel() {
        if ownsAnalysis { model.cancelAnalysis() }
    }
}
