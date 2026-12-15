import EditorCore
import SwiftUI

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
    @ObservedObject var player: PlayerEngine
    let clip: Clip
    let property: ClipProperty
    let name: String
    let limits: ClosedRange<Double>
    let percent: Bool
    let editing: (Bool) -> Void

    @FocusState private var focused: Bool
    @State private var draft = ""

    var body: some View {
        let track = KeyframeTrack.property(property)
        let time = model.project.settings.frameRate.snap(player.time)
        let value = track.value(in: clip, at: player.time)
        let disabled = !track.keys(in: clip).isEmpty && !(clip.start...clip.end).contains(time)
        let slider = Binding<Double>(get: { min(max(value, limits.lowerBound), limits.upperBound) }, set: { updated in
            focused = false
            ClipValues.apply([property: updated], to: clip.id, at: time, name: name, model: model)
        })
        VStack(spacing: 0) {
            if property == .volume {
                LabeledContent(name, value: value.formatted(.percent.precision(.fractionLength(0))))
            } else {
                numberField(value, at: time).disabled(disabled)
            }
            Slider(value: slider, in: limits, step: percent ? 0.01 : 1, onEditingChanged: editing)
                .frame(minHeight: 44)
                .accessibilityLabel(name)
                .disabled(disabled)
            KeyframeControls(model: model, player: model.player, clip: clip, track: track, name: name)
        }
        .onChange(of: clip.id) { _, _ in focused = false }
        .onChange(of: time) { _, _ in focused = false }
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
            focused = false
        }
        return HStack(spacing: 4) {
            if !focused {
                Text(property.title)
                Spacer(minLength: 0)
            }
            TextField(reading, text: text)
                .keyboardType(.numbersAndPunctuation)
                .submitLabel(.done)
                .focused($focused)
                .multilineTextAlignment(.trailing)
                .padding(.horizontal, 6)
                .frame(minWidth: 62, maxWidth: focused ? .infinity : 80, minHeight: 44)
                .background(Color(uiColor: .tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 6))
                .accessibilityLabel("\(property.title) value")
                .accessibilityHint(percent ? "Enter a percentage" : "Enter degrees")
                .onChange(of: focused) { _, active in
                    draft = ""
                    if active { model.player.pause() }
                }
                .onSubmit { commit() }
            Text(percent ? "%" : "°")
            if focused {
                Button(action: commit) {
                    Image(systemName: "checkmark").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Apply \(property.title)")
                .disabled(parsed?.isFinite != true)
            }
        }
    }
}

struct KeyframeControls: View {
    let model: EditorModel
    @ObservedObject var player: PlayerEngine
    let clip: Clip
    let track: KeyframeTrack
    @State private var showingGraph = false
    let name: String

    var body: some View {
        let rate = model.project.settings.frameRate
        let now = rate.snap(player.time)
        let keys = track.keys(in: clip)
        let (previous, current, next) = track.neighbours(in: clip, at: now, project: model.project)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                navigation(previous, next, now: now, filled: current != nil)
                if !keys.isEmpty { options(now, current: current) }
            }
            VStack(spacing: 0) {
                navigation(previous, next, now: now, filled: current != nil)
                if !keys.isEmpty { options(now, current: current) }
            }
        }
        .sheet(isPresented: $showingGraph) {
            KeyframeGraphSheet(model: model, clipID: clip.id, property: track.graphProperty, name: name)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.accentColor)
    }

    private func navigation(_ previous: Time?, _ next: Time?, now: Time, filled: Bool) -> some View {
        HStack(spacing: 0) {
            arrow(previous, forward: false)
            Button { toggle(now, filled: filled) } label: {
                Image(systemName: filled ? "diamond.fill" : "diamond").frame(width: 44, height: 44)
            }
            .accessibilityLabel("\(filled ? "Remove" : "Add") \(name) keyframe")
            .disabled(!(clip.start...clip.end).contains(now))
            arrow(next, forward: true)
        }
    }

    private func arrow(_ time: Time?, forward: Bool) -> some View {
        Button {
            if let time {
                model.player.pause()
                model.editorSeek(time)
            }
        } label: {
            Image(systemName: forward ? "chevron.right" : "chevron.left").frame(width: 44, height: 44)
        }
        .accessibilityLabel("\(forward ? "Next" : "Previous") \(name) keyframe")
        .disabled(time == nil)
    }

    private func options(_ time: Time, current: EditorCore.Keyframe?) -> some View {
        Menu {
            Button {
                model.player.pause()
                showingGraph = true
            } label: {
                Label("Open keyframe graph", systemImage: "chart.xyaxis.line")
            }
            .accessibilityIdentifier("keyframe.graph")
            if let current {
                let easing = Binding<Easing>(get: { current.easing }, set: { setEasing($0, at: time, value: current.value) })
                Picker("Easing", selection: easing) {
                    if current.easing.isCustom { Text("Custom").tag(current.easing) }
                    ForEach(Easing.presets, id: \.self) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.inline)
            }
            Button("Clear \(name) keyframes", role: .destructive) {
                model.player.pause()
                model.edit("Clear keyframes") {
                    switch track {
                    case .lookIntensity: try $0.setLUTIntensityKeyframing(false, of: clip.id, at: time)
                    case let .property(property): try $0.clearKeyframes(property, of: clip.id)
                    case let .mask(mask, parameter):
                        try $0.clearMaskKeyframes(parameter, of: mask.id, in: clip.id)
                    case let .parameter(effect, parameter):
                        try $0.setKeyframing(false, parameter: parameter.key, of: effect.id, in: clip.id, at: time)
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
        }
        .accessibilityLabel("\(name) keyframe options")
    }

    private func toggle(_ time: Time, filled: Bool) {
        model.player.pause()
        let value = track.value(in: clip, at: time)
        model.edit(filled ? "Remove keyframe" : "Add keyframe") {
            switch track {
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

    private func setEasing(_ easing: Easing, at time: Time, value: Double) {
        model.player.pause()
        model.edit("Keyframe easing") {
            switch track {
            case .lookIntensity:
                try $0.setLUTIntensityKeyframeEasing(easing, of: clip.id, at: time)
            case let .property(property):
                try $0.setKeyframe(property, of: clip.id, at: time, value: value, easing: easing)
            case let .mask(mask, parameter):
                try $0.setMaskKeyframe(parameter, of: mask.id, in: clip.id, at: time, value: value, easing: easing)
            case let .parameter(effect, parameter):
                try $0.setEffectKeyframeEasing(easing, parameter: parameter.key, of: effect.id, in: clip.id, at: time)
            }
        }
    }
}
