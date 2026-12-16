import EditorCore
import SwiftUI

struct ClipTimingControls: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    let video: Bool
    @State private var editing = false
    @State private var error: String?

    var body: some View {
        if clip.freeze {
            Label("Frozen frame · trim to change the hold", systemImage: "pause.rectangle")
                .font(.footnote).foregroundStyle(.secondary)
        } else {
            steadySpeed
            HStack(spacing: 4) {
                Button {
                    model.player.pause()
                    error = nil
                    editing = true
                } label: {
                    Label("Speed ramp", systemImage: "chart.xyaxis.line")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(StudioButton())
                .accessibilityLabel("Edit speed ramp")
                .popover(isPresented: $editing) {
                    SpeedRampEditor(model: model, clip: clip)
                        .presentationCompactAdaptation(.popover)
                }
                Menu {
                    ForEach(SpeedRampPreset.allCases, id: \.self) { preset in
                        Button(preset.title) { perform { model.applySpeedRampPreset(preset) } }
                    }
                    if clip.speedRamp != nil {
                        Divider()
                        Button("Remove ramp", role: .destructive) { perform { model.clearSpeedRamp() } }
                    }
                } label: {
                    Image(systemName: "chevron.down.circle").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Speed ramp presets")
            }
            if clip.speedRamp != nil {
                Text("A steady speed replaces the ramp. Later clips move with the new duration.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle("Reverse", isOn: Binding(get: { clip.reversed }, set: { value in
                perform { model.setReversed(value) }
            })).frame(minHeight: 44)
            if clip.reversed {
                ReverseStatus(progress: model.reverseProgress, media: clip.mediaID,
                              tracked: clip.masks.contains(where: \.hasTrackedRedaction))
            }
            if video {
                Picker("Slow motion", selection: Binding(get: { clip.slowMotionQuality }, set: { quality in
                    perform { model.setSlowMotionQuality(quality) }
                })) {
                    ForEach(SlowMotionQuality.allCases, id: \.self) { quality in Text(quality.title).tag(quality) }
                }.pickerStyle(.menu).frame(minHeight: 44)
                if clip.slowMotionQuality == .opticalFlow {
                    Text("Optical flow creates intermediate frames and can slow preview.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Menu {
                    ForEach([0.25, 0.5, 1, 2, 3, 5, 10], id: \.self) { length in
                        Button("\(length.formatted()) s") { freeze(length) }
                    }
                } label: {
                    Label("Freeze at playhead", systemImage: "pause.rectangle")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }.buttonStyle(StudioButton())
            }
            if let error { Text(error).font(.footnote).foregroundStyle(.orange) }
        }
    }

    private var steadySpeed: some View {
        let detail = clip.speedRamp == nil ? "\(clip.speed.formatted())×" : "Ramp · \(clip.speedRamp?.count ?? 0) keys"
        return Menu {
            ForEach([0.05, 0.1, 0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 4, 8, 12, 16, 20], id: \.self) { speed in
                Button("\(speed.formatted())×") {
                    perform {
                        model.setSpeed(speed)
                        return model.selectedClip?.speedRamp == nil &&
                            (model.selectedClip != clip || clip.speed == speed)
                    }
                }
            }
        } label: {
            LabeledContent("Speed", value: detail).frame(minHeight: 44).contentShape(Rectangle())
        }.accessibilityLabel("Clip speed").accessibilityValue(detail)
    }

    private func perform(_ change: () -> Bool) {
        guard model.selection == clip.id else { return }
        model.player.pause()
        error = change() ? nil : "Check linked tracks, locks and available space."
    }

    private func freeze(_ length: Double) {
        model.player.pause()
        guard clip.range.contains(model.project.settings.frameRate.snap(model.player.time)) else {
            error = "Move the playhead inside this clip first."
            return
        }
        perform { model.freezeFrame(duration: Time(seconds: length)) }
    }
}

private struct ReverseStatus: View {
    @ObservedObject var progress: ReverseProgress
    let media: UUID
    let tracked: Bool
    var body: some View {
        if progress.mediaIDs.contains(media) {
            ProgressView(value: progress.fraction) { Text("Preparing reverse · silent preview") }
                .font(.caption)
            if tracked {
                Text("Wait for reverse to finish before checking the tracked mask.")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
    }
}
