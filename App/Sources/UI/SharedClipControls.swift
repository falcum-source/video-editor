import EditorCore
import SwiftUI

/// Motion and fades use the inspector's existing sections. The single-clip
/// scope keeps fit, typed entry, keyframes and motion path editing available.
struct SharedClipControls<Single: View>: View {
    let model: EditorModel
    let group: EffectSelection
    let primaryName: String?
    @Binding var tool: InspectorTool?
    @ViewBuilder let single: () -> Single
    @State private var individual = false

    var body: some View {
        VStack(spacing: 1) {
            InspectorTools(video: true, hasSound: false, selection: $tool, section: .shared)
                .disabled(model.isDragging)
            if tool == .motion || tool == .fades {
                if let primaryName {
                    HStack(spacing: 1) {
                        scope(false, label: "All \(group.clips.count)")
                        scope(true, label: "This clip")
                    }
                    .disabled(model.isDragging)
                    if individual {
                        Text(primaryName).lineLimit(1).truncationMode(.middle)
                            .font(.caption).foregroundStyle(Studio.muted)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 6)
                        single()
                    }
                }
                if !individual || primaryName == nil {
                    if !group.blocked {
                        let rows = tool == .motion ? SharedClipAdjustment.motionRows : SharedClipAdjustment.fadeRows
                        ForEach(rows, id: \.self) { row in
                            SharedAdjustmentRow(model: model, group: group, adjustment: row)
                            Divider()
                        }
                    }
                }
            }
        }
        .disabled(!model.isOpen || model.isRecordingVoiceOver)
        .onChange(of: primaryName == nil) { _, _ in individual = false }
    }

    private func scope(_ one: Bool, label: String) -> some View {
        Button { individual = one } label: {
            Text(label).font(.caption.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(individual == one ? Studio.sky : Studio.muted)
                .background(individual == one ? Studio.header : WorkspaceStrip.surface)
                .overlay { Rectangle().strokeBorder(individual == one ? Studio.sky : WorkspaceStrip.edge) }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(one ? "Edit this clip only" : "Edit all \(group.clips.count) video clips")
        .accessibilityAddTraits(individual == one ? .isSelected : [])
        .accessibilityIdentifier(one ? "shared.scope.clip" : "shared.scope.all")
    }
}

private struct SharedAdjustmentRow: View {
    let model: EditorModel
    let group: EffectSelection
    let adjustment: SharedClipAdjustment

    var body: some View {
        let animated = adjustment.animatedClip(group)
        let rate = model.project.settings.frameRate
        let limits = adjustment.limits(group, rate: rate)
        AnimatedReadout(clock: model.player.clock, rate: rate, clip: animated ?? group.clips[0],
                        animated: animated != nil) { time in
            controls(at: time, rate: rate, animated: animated != nil, limits: limits)
        }
    }

    private func controls(at time: Time, rate: FrameRate, animated: Bool, limits: ClosedRange<Double>) -> some View {
        let sample = adjustment.read(group, rate: rate, at: time)
        let value = sample.value
        let reading = sample.mixed ? "—" : display(value, rate: rate)
        let restriction = adjustment.restriction(group, rate: rate, at: time)
        let slider = Binding<Double>(
            get: { min(max(value, limits.lowerBound), limits.upperBound) },
            set: { apply($0) }
        )
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) {
                        Text(adjustment.title)
                        Spacer(minLength: 0)
                        Text(reading).foregroundStyle(Studio.sky)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(adjustment.title)
                        Text(reading).minimumScaleFactor(0.65).foregroundStyle(Studio.sky)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    guard !model.isDragging else { return }
                    model.player.pause()
                    apply(adjustment.reset)
                } label: {
                    Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reset \(adjustment.title) on selected clips")
                .disabled(model.isDragging || restriction != nil || (!sample.mixed && value == adjustment.reset))
            }
            if let restriction {
                Text(restriction).font(.caption2).foregroundStyle(Studio.muted)
            } else if animated {
                Text("Updates animated clips at the playhead.").font(.caption2).foregroundStyle(Studio.muted)
            } else if adjustment == .fadeIn || adjustment == .fadeOut {
                Text("Up to \(rate.timecode(rate.time(ofFrame: Int64(limits.upperBound)))) on all clips.")
                    .font(.caption2).foregroundStyle(Studio.muted)
            }
            InspectorSlider(model: model, label: adjustment.title, reading: sample.mixed ? "Mixed" : reading,
                            value: slider, limits: limits.upperBound > 0 ? limits : 0...1,
                            step: step, action: action, identifier: "shared." + adjustment.title)
                .disabled(restriction != nil || limits.upperBound == 0)
        }
        .font(.caption.monospacedDigit())
        .padding(.horizontal, 6)
        .background(WorkspaceStrip.surface)
    }

    private var action: String { adjustment.title + " on selected clips" }
    private var step: Double {
        switch adjustment {
        case .fadeIn, .fadeOut, .motion(.rotation): return 1
        default: return 0.01
        }
    }

    private func display(_ value: Double, rate: FrameRate) -> String {
        switch adjustment {
        case .fadeIn, .fadeOut: return rate.timecode(rate.time(ofFrame: Int64(value)))
        case .motion(.rotation): return value.formatted(.number.precision(.fractionLength(0...1))) + "°"
        default: return value.formatted(.percent.precision(.fractionLength(0...1)))
        }
    }

    private func apply(_ value: Double) {
        guard model.isOpen, !model.retired, !model.isRecordingVoiceOver,
              model.timelinePath == group.path, model.selection == group.primary,
              model.selectedClipIDs == group.chosen else { return }
        let time = model.player.time
        let dragging = model.isDragging
        let done = model.edit(action) {
            try adjustment.apply(value, to: group, in: &$0, at: time, dragging: dragging)
        }
        if !done, model.message == nil {
            model.message = "No shared change was made. Check the selection and playhead or edit one clip at a time."
        }
    }
}
