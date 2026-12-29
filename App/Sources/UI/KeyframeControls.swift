import Combine
import EditorCore
import SwiftUI

// Values change once per project frame. A diamond with no keys only needs
// to refresh when the playhead enters or leaves the clip.
struct AnimatedReadout<Content: View>: View {
    let clock: PlayheadClock
    let rate: FrameRate
    let clip: Clip
    let animated: Bool
    var followEdges = false
    @ViewBuilder let content: (Time) -> Content
    @State private var displayed: Time?

    var body: some View {
        let start = clip.start, end = clip.end
        let ticks = animated || followEdges ? clock.$time.eraseToAnyPublisher() : Empty<Time, Never>().eraseToAnyPublisher()
        let frames = ticks.map { [rate, animated] time -> Time in
            let now = rate.snap(time)
            if now < start { return start - rate.frame }
            if now > end { return end + rate.frame }
            return animated ? now : start
        }.removeDuplicates()
        content(displayed ?? rate.snap(clock.time))
            .onReceive(frames) { frame in
                if displayed != frame { displayed = frame }
            }
    }
}

struct EffectKeyframes: View {
    let model: EditorModel
    let clip: Clip
    let effect: Effect
    let parameter: EffectParameter

    var body: some View {
        KeyframeControls(model: model, player: model.player, clip: clip, track: .parameter(effect, parameter), name: parameter.title)
    }
}

struct ClipAdjustment: View {
    let model: EditorModel
    let player: PlayerEngine
    let clip: Clip
    let property: ClipProperty
    let name: String
    let limits: ClosedRange<Double>
    let percent: Bool

    @FocusState.Binding var editingNumber: ClipProperty?
    private var focused: Bool { editingNumber == property }
    @State private var draft = ""
    @State private var focusedAt: Time?

    var body: some View {
        let track = KeyframeTrack.property(property)
        AnimatedReadout(clock: player.clock, rate: model.project.settings.frameRate, clip: clip,
                        animated: focused || !track.keys(in: clip).isEmpty) { frame in
            controls(track, at: frame)
        }
    }

    private func controls(_ track: KeyframeTrack, at time: Time) -> some View {
        let value = track.value(in: clip, at: time)
        let disabled = !track.keys(in: clip).isEmpty && !(clip.start...clip.end).contains(time)
        let slider = Binding<Double>(get: { min(max(value, limits.lowerBound), limits.upperBound) }, set: { updated in
            if editingNumber != nil { editingNumber = nil }
            ClipValues.apply([property: updated], to: clip.id, at: time, name: name, model: model)
        })
        return VStack(spacing: 0) {
            VStack(spacing: 0) {
                if property == .volume {
                    LabeledContent(name, value: value.formatted(.percent.precision(.fractionLength(0))))
                } else {
                    numberField(value, at: time).disabled(disabled)
                }
                InspectorSlider(model: model, label: name,
                                reading: percent ? value.formatted(.percent) : value.formatted(),
                                value: slider, limits: limits, step: percent ? 0.01 : 1)
                    .disabled(disabled)
            }
            .id(property)
            KeyframeControls(model: model, player: model.player, clip: clip, track: track, name: name)
        }
        .onChange(of: clip.id) { _, _ in if focused { editingNumber = nil } }
        .onChange(of: time) { _, _ in
            if focused, let focusedAt, focusedAt != model.project.settings.frameRate.snap(player.time) { editingNumber = nil }
        }
    }

    private func numberField(_ value: Double, at time: Time) -> some View {
        let factor = percent ? 100.0 : 1.0
        let reading = (value * factor).formatted(.number.grouping(.never).precision(.fractionLength(0...2)))
        let text = Binding(get: { focused ? draft : reading }, set: { draft = $0 })
        let parsed = Double(draft.replacingOccurrences(of: ",", with: "."))
        func commit() {
            if let parsed, parsed.isFinite {
                ClipValues.apply([property: parsed / factor], to: clip.id, at: time, name: name, model: model)
            }
            if focused { editingNumber = nil }
        }
        return HStack(spacing: 4) {
            if !focused {
                Text(property.title)
                Spacer(minLength: 0)
            }
            TextField(reading, text: text)
                .keyboardType(.numbersAndPunctuation)
                .submitLabel(.done)
                .focused($editingNumber, equals: property)
                .multilineTextAlignment(.trailing)
                .padding(.horizontal, 6)
                .frame(minWidth: 62, maxWidth: focused ? .infinity : 80, minHeight: 44)
                .background(Studio.card)
                .overlay { Rectangle().strokeBorder(WorkspaceStrip.edge).allowsHitTesting(false) }
                .accessibilityLabel("\(property.title) value")
                .accessibilityHint(percent ? "Enter a percentage" : "Enter degrees")
                .onChange(of: focused) { _, active in
                    draft = ""
                    if active { model.player.pause() }
                    focusedAt = active ? model.project.settings.frameRate.snap(player.time) : nil
                }
                .onSubmit { commit() }
            Text(percent ? "%" : "°")
            if focused {
                Button(action: commit) {
                    Image(systemName: "checkmark").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Apply \(property.title)")
                .disabled(parsed?.isFinite != true)
            }
        }
    }
}

/// Keep the same buttons alive when a nested colour, mask or effect row
/// crosses a width breakpoint. A tab resize must not dismiss the graph.
private struct KeyframeNavigationLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = InspectorSizing.navigation(width: proposal.width ?? 132)
        return frames.reduce(CGRect.null) { $0.union($1) }.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = InspectorSizing.navigation(width: bounds.width)
        for (button, frame) in zip(subviews, frames) {
            button.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                         anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

struct KeyframeControls: View {
    let model: EditorModel
    let player: PlayerEngine
    let clip: Clip
    let track: KeyframeTrack
    private enum Panel: String, Identifiable {
        case graph, times
        var id: String { rawValue }
    }
    @State private var panel: Panel?
    let name: String

    var body: some View {
        AnimatedReadout(clock: player.clock, rate: model.project.settings.frameRate, clip: clip,
                        animated: !track.keys(in: clip).isEmpty, followEdges: true) { now in
            controls(at: now)
        }
    }

    private var canEdit: Bool {
        guard !model.isDragging, let current = model.selection else { return false }
        return current == clip.id || model.soundClip(of: current)?.id == clip.id
    }

    private func controls(at now: Time) -> some View {
        let keys = track.keys(in: clip)
        let (previous, current, next) = track.neighbours(in: clip, at: now, project: model.project)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                navigation(previous, next, now: now, filled: current != nil)
                if !keys.isEmpty { options(now, current: current) }
            }
            VStack(spacing: 0) {
                navigation(previous, next, now: now, filled: current != nil)
                if !keys.isEmpty { options(now, current: current) }
            }
        }
        .sheet(item: $panel) { panel in
            switch panel {
            case .graph:
                KeyframeGraphSheet(model: model, clipID: clip.id, property: track.graphProperty, name: name)
            case .times:
                KeyframeTimePicker(model: model, clip: clip, track: track, name: name)
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(Studio.sky)
    }

    private func navigation(_ previous: Time?, _ next: Time?, now: Time, filled: Bool) -> some View {
        KeyframeNavigationLayout {
            arrow(previous, forward: false)
            Button { toggle(now, filled: filled) } label: {
                Image(systemName: filled ? "diamond.fill" : "diamond")
                    .foregroundStyle(filled ? Studio.gold : Studio.sky)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("\(filled ? "Remove" : "Add") \(name) keyframe")
            .disabled(!(clip.start...clip.end).contains(now))
            arrow(next, forward: true)
        }
    }

    private func arrow(_ time: Time?, forward: Bool) -> some View {
        Button {
            if let time, canEdit {
                model.player.pause()
                model.editorSeek(time)
            }
        } label: {
            Image(systemName: forward ? "chevron.right" : "chevron.left").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("\(forward ? "Next" : "Previous") \(name) keyframe")
        .disabled(time == nil)
    }

    private func options(_ time: Time, current: EditorCore.Keyframe?) -> some View {
        Menu {
            Button {
                guard canEdit else { return }
                model.player.pause()
                panel = .graph
            } label: {
                Label("Open keyframe graph", systemImage: "chart.xyaxis.line")
            }
            .accessibilityIdentifier("keyframe.graph")
            Button {
                guard canEdit else { return }
                model.player.pause()
                panel = .times
            } label: {
                Label("Go to keyframe", systemImage: "list.bullet")
            }
            .accessibilityIdentifier("keyframe.times")
            if let current {
                let easing = Binding<Easing>(get: { current.easing }, set: { setEasing($0, at: time) })
                Picker("Easing", selection: easing) {
                    if current.easing.isCustom { Text("Custom").tag(current.easing) }
                    ForEach(Easing.presets, id: \.self) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.inline)
            }
            Button("Clear \(name) keyframes", role: .destructive) {
                guard canEdit else { return }
                model.player.pause()
                model.edit("Clear keyframes") {
                    switch track {
                    case let .color(parameter): try $0.setColorKeyframing(parameter, false, of: clip.id, at: time)
                    case .lookIntensity: try $0.setLUTIntensityKeyframing(false, of: clip.id, at: time)
                    case let .property(property): try $0.clearKeyframes(property, of: clip.id)
                    case let .mask(mask, parameter):
                        try $0.clearMaskKeyframes(parameter, of: mask.id, in: clip.id)
                    case let .audio(effect, parameter):
                        try $0.setAudioEffectKeyframing(false, parameter: parameter.key, of: effect.id, in: clip.id, at: time)
                    case let .parameter(effect, parameter):
                        try $0.setKeyframing(false, parameter: parameter.key, of: effect.id, in: clip.id, at: time)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                Text("Curve").font(.caption2)
            }
            .foregroundStyle(current == nil ? Studio.muted : Studio.gold)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("\(name) keyframe options")
    }

    private func toggle(_ displayed: Time, filled: Bool) {
        guard canEdit else { return }
        model.player.pause()
        // The unanimated diamond represents the whole clip. Read the actual frame on tap.
        let time = track.keys(in: clip).isEmpty ? model.project.settings.frameRate.snap(player.time) : displayed
        guard (clip.start...clip.end).contains(time) else { return }
        let value = track.value(in: clip, at: time)
        model.edit(filled ? "Remove keyframe" : "Add keyframe") {
            switch track {
            case let .color(parameter):
                if filled {
                    try $0.removeColorKeyframe(parameter, of: clip.id, at: time)
                } else if track.keys(in: clip).isEmpty {
                    try $0.setColorKeyframing(parameter, true, of: clip.id, at: time)
                } else {
                    try $0.setColorValue(parameter, value, of: clip.id, at: time)
                }
            case .lookIntensity:
                if filled {
                    try $0.removeLUTIntensityKeyframe(of: clip.id, at: time)
                } else if track.keys(in: clip).isEmpty {
                    try $0.setLUTIntensityKeyframing(true, of: clip.id, at: time)
                } else {
                    try $0.setLUTIntensity(value, of: clip.id, at: time)
                }
            case let .property(property):
                if filled { try $0.removeKeyframe(property, of: clip.id, at: time) }
                else { try $0.setKeyframe(property, of: clip.id, at: time, value: value) }
            case let .mask(mask, parameter):
                if filled {
                    try $0.removeMaskKeyframe(parameter, of: mask.id, in: clip.id, at: time)
                } else {
                    try $0.setMaskKeyframe(parameter, of: mask.id, in: clip.id, at: time, value: value)
                }
            case let .audio(effect, parameter):
                if filled {
                    try $0.removeAudioEffectKeyframe(parameter: parameter.key, of: effect.id, in: clip.id, at: time)
                } else if track.keys(in: clip).isEmpty {
                    try $0.setAudioEffectKeyframing(true, parameter: parameter.key, of: effect.id, in: clip.id, at: time)
                } else {
                    try $0.setAudioEffectParameter(parameter.key, of: effect.id, in: clip.id, to: value, at: time)
                }
            case let .parameter(effect, parameter):
                if filled {
                    try $0.removeEffectKeyframe(parameter: parameter.key, of: effect.id, in: clip.id, at: time)
                } else if track.keys(in: clip).isEmpty {
                    try $0.setKeyframing(true, parameter: parameter.key, of: effect.id, in: clip.id, at: time)
                } else {
                    try $0.setEffectParameter(parameter.key, of: effect.id, in: clip.id, to: value, at: time)
                }
            }
        }
    }

    private func setEasing(_ easing: Easing, at time: Time) {
        guard canEdit else { return }
        model.player.pause()
        model.edit("Keyframe easing") {
            switch track {
            case let .color(parameter):
                try $0.setColorKeyframeEasing(parameter, easing, of: clip.id, at: time)
            case .lookIntensity:
                try $0.setLUTIntensityKeyframeEasing(easing, of: clip.id, at: time)
            case let .property(property):
                try $0.setKeyframeEasing(easing, property, of: clip.id, at: time)
            case let .mask(mask, parameter):
                try $0.setMaskKeyframeEasing(easing, parameter, of: mask.id, in: clip.id, at: time)
            case let .audio(effect, parameter):
                try $0.setAudioEffectKeyframeEasing(easing, parameter: parameter.key, of: effect.id, in: clip.id, at: time)
            case let .parameter(effect, parameter):
                try $0.setEffectKeyframeEasing(easing, parameter: parameter.key, of: effect.id, in: clip.id, at: time)
            }
        }
    }
}
