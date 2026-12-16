import EditorCore
import SwiftUI

struct SceneDetectionButton: View {
    let model: EditorModel
    let clip: Clip
    @State private var input: Clip?
    @Environment(\.horizontalSizeClass) private var widthClass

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
            .popover(item: $input) { source in
                SceneDetectionSheet(model: model, clip: source, progress: model.analysis)
                    .frame(idealWidth: widthClass == .regular ? 390 : nil, idealHeight: 484)
                    .presentationCompactAdaptation(.sheet)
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
    @State private var subclips = false
    @State private var busy = false
    @Environment(\.dynamicTypeSize) private var textSize
    private let slate = Color(red: 0.106, green: 0.118, blue: 0.149)
    private let sky = Color(red: 0.49, green: 0.75, blue: 1)

    private var ownsAnalysis: Bool {
        busy && progress.kind == .scenes && progress.clipID == clip.id
    }

    private var splitLocked: Bool {
        model.linkedClips(of: clip.id).contains { member in
            guard let at = model.project.locate(member.id) else { return true }
            return model.project.tracks[at.track].locked
        }
    }

    private var canRun: Bool {
        guard !busy, !progress.isRunning, !model.isDragging else { return false }
        guard let cuts else { return true }
        return !cuts.isEmpty && measured == settings && (split || markers || subclips) && !(split && splitLocked)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.split.3x1").foregroundStyle(sky)
                Text("Scene edit detection").font(.subheadline.bold()).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button { dismiss() } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .disabled(busy)
                .accessibilityLabel("Close scene detection")
            }
            .padding(.leading, 14)
            .background(Color.white.opacity(0.04))
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let cuts {
                        preview(cuts)
                    } else {
                        Text(model.project.mediaItem(clip.mediaID)?.name ?? "Video").lineLimit(1).bold()
                        Text("Find hard cuts in this clip. Fades and dissolves are skipped.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    detectionControls
                    VStack(spacing: 0) {
                        output("Cut at each scene change", $split)
                        output("Add markers", $markers)
                        output("Make subclips in a new bin", $subclips)
                    }
                    .background(Color.white.opacity(0.05), in: .rect(cornerRadius: 6))
                }
                .padding(12)
                .disabled(busy)
            }
            Divider()
            footer.padding(10)
        }
        .buttonStyle(.plain)
        .font(.subheadline.monospacedDigit())
        .tint(sky)
        .background(slate)
        .presentationBackground(slate)
        .presentationDetents(textSize.isAccessibilitySize ? [.large] : [.height(492), .large])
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

    private func output(_ title: String, _ option: Binding<Bool>) -> some View {
        Button { option.wrappedValue.toggle() } label: {
            HStack {
                Image(systemName: option.wrappedValue ? "checkmark.square.fill" : "square")
                    .foregroundStyle(option.wrappedValue ? sky : Color.secondary)
                Text(title)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityValue(option.wrappedValue ? "On" : "Off")
    }

    private var detectionControls: some View {
        VStack(spacing: 0) {
            slider("Sensitivity", settings.sensitivity.formatted(.percent),
                   value: $settings.sensitivity, range: 0...1, step: 0.01)
            let seconds = settings.minimumShot.seconds.formatted(.number.precision(.fractionLength(1))) + " s"
            slider("Shortest shot", seconds, value: Binding(get: { settings.minimumShot.seconds },
                   set: { settings.minimumShot = EditorCore.Time(seconds: $0) }),
                   range: SceneDetectionSettings.minimumShotRange, step: 0.1)
            Toggle("Ignore flashes", isOn: $settings.suppressFlashes).frame(minHeight: 44)
        }
        .padding(.horizontal, 10)
        .background(Color.white.opacity(0.05), in: .rect(cornerRadius: 6))
    }

    private func slider(_ label: String, _ detail: String, value: Binding<Double>,
                        range: ClosedRange<Double>, step: Double) -> some View {
        let stacked = textSize >= .xxLarge
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        return layout {
            Text(label).frame(width: stacked ? nil : 96, alignment: .leading).accessibilityHidden(true)
            Slider(value: value, in: range, step: step)
                .accessibilityLabel(label).accessibilityValue(detail)
                .frame(minWidth: 44, minHeight: 44)
            Text(detail).foregroundStyle(sky).frame(minWidth: 50, alignment: .trailing).accessibilityHidden(true)
        }
        .padding(.vertical, stacked ? 6 : 0)
    }

    @ViewBuilder
    private var footer: some View {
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
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    if cuts?.isEmpty == true {
                        Text("Try increasing sensitivity or reducing the shortest shot.")
                    } else if split && splitLocked {
                        Text("Unlock linked tracks or turn off cutting.")
                    } else if !split && !markers && !subclips {
                        Text("Choose at least one action to apply.")
                    } else {
                        if split && clip.linkID != nil { Text("Linked clips will also be cut.") }
                        if subclips, let item = model.project.mediaItem(clip.mediaID) {
                            let name = EditorModel.shotBinName(item.name)
                            Label(name, systemImage: "folder")
                                .foregroundStyle(sky).lineLimit(1).truncationMode(.middle)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("New bin, \(name)")
                                .accessibilityIdentifier("scene.newBin")
                        } else {
                            Text("Undo restores all changes together.")
                        }
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button(action: run) {
                    Text(cuts == nil ? "Analyse" : "Apply")
                        .fontWeight(.semibold)
                        .padding(.horizontal, 14)
                        .frame(minWidth: 88, minHeight: 44)
                        .background(sky, in: .rect(cornerRadius: 5))
                        .foregroundStyle(.black)
                }
                .layoutPriority(1)
                .disabled(!canRun)
                .opacity(canRun ? 1 : 0.45)
            }
        }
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
            } else if await model.detectScenes(in: clip.id, settings: settings, split: split,
                                               markers: markers, subclips: subclips) {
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
