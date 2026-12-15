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
    let path: WritableKeyPath<Clip, Double>
    let name: String
    let limits: ClosedRange<Double>
    let percent: Bool
    let editing: (Bool) -> Void

    var body: some View {
        let track = KeyframeTrack.property(property)
        let time = model.project.settings.frameRate.snap(player.time)
        let value = track.value(in: clip, at: player.time)
        let reading = (value * (percent ? 100 : 1)).formatted(.number.precision(.fractionLength(0)))
        let slider = Binding<Double>(get: { min(max(value, limits.lowerBound), limits.upperBound) }, set: { updated in
            guard model.selection == clip.id else { return }
            if track.keys(in: clip).isEmpty {
                model.adjustSelection(name) { $0[keyPath: path] = updated }
            } else {
                let easing = track.neighbours(in: clip, at: time, project: model.project).current?.easing ?? .linear
                model.edit(name) {
                    try $0.setKeyframe(property, of: clip.id, at: time, value: updated, easing: easing)
                }
            }
        })
        VStack(spacing: 0) {
            LabeledContent(name, value: "\(reading)\(percent ? "%" : "°")")
            Slider(value: slider, in: limits, step: percent ? 0.01 : 1, onEditingChanged: editing)
                .frame(minHeight: 44)
                .accessibilityLabel(name)
                .disabled(!track.keys(in: clip).isEmpty && !(clip.start...clip.end).contains(time))
            KeyframeControls(model: model, player: model.player, clip: clip, track: track, name: name)
        }
    }
}

struct KeyframeControls: View {
    let model: EditorModel
    @ObservedObject var player: PlayerEngine
    let clip: Clip
    let track: KeyframeTrack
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
            if let current {
                let easing = Binding<Easing>(get: { current.easing }, set: { setEasing($0, at: time, value: current.value) })
                Picker("Easing", selection: easing) {
                    ForEach(Easing.allCases, id: \.self) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.inline)
            }
            Button("Clear \(name) keyframes", role: .destructive) {
                model.player.pause()
                model.edit("Clear keyframes") {
                    switch track {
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
