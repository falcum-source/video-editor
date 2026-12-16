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
        let count = effect.parameters[parameter.key]?.keyframes.count ?? 0
        let description = "\(channel), \(effect.mixerTitle), \(parameter.title)"
        let keys = count == 1 ? "1 keyframe" : "\(count) keyframes"
        HStack(spacing: 2) {
            Button(action: open) {
                Image(systemName: count == 0 ? "diamond" : "diamond.fill")
                    .foregroundStyle(count == 0 ? Studio.sky : Studio.gold)
                    .frame(width: 48, height: 48).contentShape(Rectangle())
            }
            .accessibilityLabel("Automate \(description)")
            .accessibilityValue(keys)
            .accessibilityIdentifier("mixer.automate.\(parameter.key)")
            .disabled(model.isDragging)
            if count > 0 {
                Button(action: open) {
                    ViewThatFits(in: .horizontal) {
                        HStack { Text(parameter.title); Spacer(minLength: 0); Text(keys).foregroundStyle(Studio.gold) }
                        VStack(alignment: .leading) { Text(parameter.title); Text(keys).foregroundStyle(Studio.gold) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Edit \(description)")
                .accessibilityValue(keys)
                .disabled(model.isDragging)
            } else {
                let value = effect.value(parameter.key, at: .zero)
                MixerSlider(model: model, name: parameter.title, channel: "\(channel), \(effect.mixerTitle)", value: value,
                            range: parameter.range, readout: String(format: "%.2f", value) + parameter.unit,
                            reset: parameter.defaultValue, stacked: true) {
                    model.setMixEffectParameter(parameter.key, of: effect.id, in: strip, to: $0)
                }
            }
        }
        .sheet(isPresented: $editing) {
            MixerAutomation(model: model, player: model.player, channel: channel, strip: strip,
                            effectID: effect.id, parameter: parameter)
                .presentationDetents([.height(352), .large])
                .preferredColorScheme(.dark)
                .interactiveDismissDisabled(model.isDragging)
        }
    }

    private func open() {
        guard !model.isDragging else { return }
        model.player.pause()
        editing = true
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
                    Text("\(channel) · \(effect?.mixerTitle ?? "Insert")").font(.caption).foregroundStyle(Studio.muted)
                    Text(parameter.title).font(.headline)
                }
                Spacer()
                Button { player.togglePlay() } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 44, height: 44)
                }.accessibilityLabel(playing ? "Pause automation" : "Play automation")
                Button { dismiss() } label: {
                    Text("Done").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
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
                                        parameter: parameter, rate: model.project.settings.frameRate,
                                        duration: model.project.duration)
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
struct MixerPlayhead: View {
    let model: EditorModel
    @ObservedObject var clock: PlayheadClock
    let rate: FrameRate
    let duration: Time

    var body: some View {
        let time = rate.snap(clock.time)
        let player = model.player
        let last = max(1, rate.frameIndex(at: duration))
        let stamp = Text(rate.timecode(time)).monospacedDigit()
            .accessibilityIdentifier("mixer.automation.time")
        let previous = Button { step(-1) } label: {
            Image(systemName: "backward.frame").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("Previous frame")
        .disabled(time <= .zero)
        let next = Button { step(1) } label: {
            Image(systemName: "forward.frame").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("Next frame")
        .disabled(time >= duration)
        return VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack { previous; Spacer(minLength: 0); stamp; Spacer(minLength: 0); next }
                VStack(spacing: 0) {
                    stamp
                    HStack { previous; Spacer(minLength: 0); next }
                }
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
    let duration: Time
    @State private var stopping = false

    var body: some View {
        let key = parameter.key
        let effectID = effect.id
        let keys = effect.parameters[key]?.keyframes ?? []
        let at = rate.snap(player.time)
        let value = effect.value(key, at: at)
        let navigation = MixerKeyframeNavigation(keys, at: at, rate: rate, duration: duration)
        let selected = navigation.current
        MixerSlider(model: model, name: "Value", channel: parameter.title, value: value,
                    range: parameter.range, readout: String(format: "%.2f", value) + parameter.unit,
                    reset: parameter.defaultValue) {
            model.setMixEffectParameter(key, of: effectID, in: strip, to: $0, at: at)
        }
        .disabled(player.isPlaying)
        HStack(spacing: 4) {
            jump(navigation.previous, forward: false)
            Button {
                if keys.isEmpty {
                    model.setMixEffectKeyframing(true, parameter: key, of: effectID, in: strip, at: at)
                } else if selected != nil {
                    model.removeMixEffectKeyframe(parameter: key, of: effectID, in: strip, at: at)
                } else {
                    model.setMixEffectParameter(key, of: effectID, in: strip, to: value, at: at)
                }
            } label: {
                ViewThatFits(in: .horizontal) {
                    Label(selected == nil ? "Add keyframe" : "Remove keyframe",
                          systemImage: selected == nil ? "diamond" : "diamond.fill")
                    Text(selected == nil ? "Add keyframe" : "Remove keyframe")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(selected == nil ? "Add keyframe" : "Remove keyframe")
            .accessibilityIdentifier("mixer.automation.key")
            .disabled(player.isPlaying)
            jump(navigation.next, forward: true)
        }
        .disabled(model.isDragging)
        if navigation.beyondEnd {
            Text("Extend the timeline to reach later keyframes.")
                .font(.footnote).foregroundStyle(Studio.gold)
        }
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
                Button(role: .destructive) { stopping = true } label: {
                    Text("Stop animating").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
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
        .accessibilityValue(frame.map { rate.timecode($0.time) } ?? "")
    }
}
