import Combine
import EditorCore
import SwiftUI

struct MixerParameter: View {
    let model: EditorModel
    let channel: String
    let strip: MixStrip
    let effect: AudioEffect
    let parameter: EffectParameter
    @State private var editing = false

    var body: some View {
        let animated = effect.parameters[parameter.key]?.isAnimated == true
        HStack(spacing: 2) {
            Button {
                model.player.pause()
                editing = true
            } label: {
                Image(systemName: animated ? "diamond.fill" : "diamond")
                    .foregroundStyle(animated ? Studio.gold : Studio.sky)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Automate \(parameter.title)")
            .accessibilityIdentifier("mixer.automate.\(parameter.key)")
            .disabled(model.isDragging)
            if animated {
                Button {
                    model.player.pause()
                    editing = true
                } label: {
                    HStack {
                        Text(parameter.title)
                        Spacer()
                        Text("\(effect.parameters[parameter.key]?.keyframes.count ?? 0) keys")
                            .foregroundStyle(Studio.gold)
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
            } else {
                let value = effect.value(parameter.key, at: .zero)
                MixerSlider(model: model, name: parameter.title, channel: channel, value: value,
                            range: parameter.range, readout: String(format: "%.2f", value) + parameter.unit,
                            reset: parameter.defaultValue) {
                    model.setMixEffectParameter(parameter.key, of: effect.id, in: strip, to: $0)
                }
            }
        }
        .sheet(isPresented: $editing) {
            MixerAutomation(model: model, player: model.player, channel: channel, strip: strip,
                            effectID: effect.id, parameter: parameter)
                .presentationDetents([.height(352), .large])
                .preferredColorScheme(.dark)
        }
    }
}

// Observe the playback position only in the open automation editor.
private struct MixerAutomation: View {
    @ObservedObject var model: EditorModel
    let player: PlayerEngine
    let channel: String
    let strip: MixStrip
    let effectID: UUID
    let parameter: EffectParameter
    @Environment(\.dismiss) private var dismiss
    @State private var playing = false

    var body: some View {
        let effect = model.project.mixEffects(strip).first { $0.id == effectID }
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(channel) · \(effect?.title ?? "Insert")").font(.caption).foregroundStyle(Studio.muted)
                    Text(parameter.title).font(.headline)
                }
                Spacer()
                Button { player.togglePlay() } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 44, height: 44)
                }.accessibilityLabel(playing ? "Pause automation" : "Play automation")
                Button("Done") { dismiss() }.frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("mixer.automation.done")
            }
            .disabled(model.isDragging)
            Divider()
            ScrollView {
                if let effect {
                    MixerPlayhead(model: model, clock: player.clock, rate: model.project.settings.frameRate,
                                  duration: model.project.duration)
                        .disabled(model.isDragging || model.project.duration == .zero)
                    MixerAutomationKeys(model: model, player: player, strip: strip, effect: effect,
                                        parameter: parameter, rate: model.project.settings.frameRate)
                } else {
                    Text("This insert was removed.")
                }
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .background(Studio.panel)
        .tint(Studio.sky)
        .onReceive(player.$isPlaying) { playing = $0 }
    }
}

// Only the frame counter and scrubber follow the display clock during playback.
private struct MixerPlayhead: View {
    let model: EditorModel
    @ObservedObject var clock: PlayheadClock
    let rate: FrameRate
    let duration: Time

    var body: some View {
        let time = rate.snap(clock.time)
        let player = model.player
        let last = max(1, rate.frameIndex(at: duration))
        return VStack(spacing: 0) {
            HStack {
                Button { step(-1) } label: {
                    Image(systemName: "backward.frame").frame(width: 44, height: 44)
                }.accessibilityLabel("Previous frame")
                Spacer()
                Text(rate.timecode(time)).monospacedDigit()
                    .accessibilityIdentifier("mixer.automation.time")
                Spacer()
                Button { step(1) } label: {
                    Image(systemName: "forward.frame").frame(width: 44, height: 44)
                }.accessibilityLabel("Next frame")
            }
            Slider(value: Binding(get: { Double(min(last, rate.frameIndex(at: time))) }, set: { value in
                player.pause()
                let next = rate.time(ofFrame: Int64(value.rounded()))
                model.editorScrub(next)
            }), in: 0...Double(last), step: 1, onEditingChanged: { active in
                if active { player.pause() }
                else { model.editorSeek(rate.snap(player.time)) }
            })
            .frame(minHeight: 44)
            .accessibilityLabel("Automation playhead")
            .accessibilityValue(rate.timecode(time))
        }
    }

    private func step(_ delta: Int) {
        model.player.pause()
        model.player.step(by: delta, frameRate: rate)
    }
}

// Player changes reach these controls immediately while paused, throttled during playback.
private struct MixerAutomationKeys: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var player: PlayerEngine
    let strip: MixStrip
    let effect: AudioEffect
    let parameter: EffectParameter
    let rate: FrameRate
    @State private var stopping = false

    var body: some View {
        let key = parameter.key
        let effectID = effect.id
        let keys = effect.parameters[key]?.keyframes ?? []
        let at = rate.snap(player.time)
        let value = effect.value(key, at: at)
        let selected = keys.first { rate.snap($0.time) == at }
        let previous = keys.last { rate.snap($0.time) < at }
        let next = keys.first { rate.snap($0.time) > at }
        MixerSlider(model: model, name: "Value", channel: parameter.title, value: value,
                    range: parameter.range, readout: String(format: "%.2f", value) + parameter.unit,
                    reset: parameter.defaultValue) {
            model.setMixEffectParameter(key, of: effectID, in: strip, to: $0, at: at)
        }
        .disabled(player.isPlaying)
        HStack(spacing: 4) {
            jump(previous, forward: false)
            Button {
                if keys.isEmpty {
                    model.setMixEffectKeyframing(true, parameter: key, of: effectID, in: strip, at: at)
                } else if selected != nil {
                    model.removeMixEffectKeyframe(parameter: key, of: effectID, in: strip, at: at)
                } else {
                    model.setMixEffectParameter(key, of: effectID, in: strip, to: value, at: at)
                }
            } label: {
                Label(selected == nil ? "Add keyframe" : "Remove keyframe",
                      systemImage: selected == nil ? "diamond" : "diamond.fill")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .accessibilityIdentifier("mixer.automation.key")
            .disabled(player.isPlaying)
            jump(next, forward: true)
        }
        .disabled(model.isDragging)
        if !keys.isEmpty {
            HStack {
                Menu {
                    ForEach(Easing.presets, id: \.self) { easing in
                        Button(easing.title) {
                            model.setMixEffectKeyframeEasing(easing, parameter: key, of: effectID, in: strip, at: at)
                        }
                    }
                } label: {
                    Label(selected?.easing.title ?? "Easing", systemImage: "waveform.path")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityIdentifier("mixer.automation.easing")
                .disabled(selected == nil)
                Spacer()
                Button("Stop animating", role: .destructive) { stopping = true }
                    .frame(minHeight: 44)
                    .confirmationDialog("Remove all keyframes and keep the current value?", isPresented: $stopping,
                                        titleVisibility: .visible) {
                        Button("Remove all keyframes", role: .destructive) {
                            model.setMixEffectKeyframing(false, parameter: key, of: effectID, in: strip, at: at)
                        }
                    }
            }
            .disabled(player.isPlaying || model.isDragging)
        } else {
            Text("Add the first keyframe, then move the playhead and adjust the value to add another.")
                .font(.footnote).foregroundStyle(Studio.muted)
        }
    }

    private func jump(_ frame: EditorCore.Keyframe?, forward: Bool) -> some View {
        Button {
            guard let frame else { return }
            player.pause()
            model.editorSeek(frame.time)
        } label: {
            Image(systemName: forward ? "chevron.right" : "chevron.left").frame(width: 44, height: 44)
        }
        .disabled(frame == nil)
        .accessibilityLabel(forward ? "Next keyframe" : "Previous keyframe")
    }
}
