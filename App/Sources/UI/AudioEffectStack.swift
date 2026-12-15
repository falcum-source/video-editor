import EditorCore
import SwiftUI

struct AudioEffectStack: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    @State private var expanded: UUID?

    var body: some View {
        VStack(spacing: 6) {
            StudioHeading("Audio effects")
            Button {
                model.player.pause()
                if let existing = clip.audioEffects.first(where: { $0.kind == .enhanceVoice }) {
                    // Reopening the controls must not replace the user's strength keyframes.
                    if !existing.enabled {
                        model.edit("Enable voice enhancement") {
                            try $0.setAudioEffectEnabled(existing.id, in: clip.id, true)
                        }
                    }
                    expanded = existing.id
                } else {
                    model.enhanceVoice(clipID: clip.id)
                }
            } label: {
                Label("Enhance voice", systemImage: "waveform.badge.mic")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(StudioButton())
            AudioRepairControls(model: model, progress: model.loudnessProgress, clip: clip, expanded: $expanded)
            HStack(spacing: 5) {
                Menu {
                    moods(nil)
                } label: {
                    Label("Sound moods", systemImage: "waveform")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .accessibilityIdentifier("audio.moods")
                Menu {
                    ForEach(AudioEffectKind.allCases.filter { $0 != .mood && $0 != .enhanceVoice }, id: \.self) { kind in
                        Button(kind.title) {
                            model.player.pause()
                            model.edit("Add \(kind.title)") { _ = try $0.addAudioEffect(kind, to: clip.id) }
                        }
                    }
                } label: {
                    Label("Add", systemImage: "plus").frame(minWidth: 54, minHeight: 44)
                }
                .accessibilityLabel("Add audio effect")
            }
            .buttonStyle(StudioButton())
            ForEach(clip.audioEffects) { effect in
                card(effect)
            }
        }
        .onChange(of: clip.audioEffects.map(\.id), initial: true) { old, new in
            if old == new { expanded = new.last }
            else if let id = new.last(where: { !old.contains($0) }) { expanded = id }
        }
    }

    private func moods(_ effect: AudioEffect?) -> some View {
        ForEach(SoundMood.Group.allCases, id: \.self) { group in
            Menu(group.title) {
                ForEach(SoundMood.allCases.filter { $0.group == group }, id: \.self) { mood in
                    Button {
                        model.player.pause()
                        if let effect {
                            model.setSoundMood(mood, of: effect.id, in: clip.id)
                        } else {
                            model.addSoundMood(mood, to: clip.id)
                        }
                    } label: {
                        Label(mood.title, systemImage: mood.symbol)
                        Text(mood.summary)
                    }
                    .disabled(effect?.mood == mood)
                }
            }
        }
    }

    private func card(_ effect: AudioEffect) -> some View {
        let open = expanded == effect.id
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button {
                    model.edit("Toggle audio effect") { try $0.setAudioEffectEnabled(effect.id, in: clip.id, !effect.enabled) }
                } label: {
                    Image(systemName: "power").foregroundStyle(effect.enabled ? Studio.sky : Studio.muted)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("\(effect.enabled ? "Bypass" : "Enable") \(effect.title)")
                Button { expanded = open ? nil : effect.id } label: {
                    Label(effect.title, systemImage: open ? "chevron.down" : "chevron.right")
                        .font(.caption.bold()).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                Button(role: .destructive) {
                    model.edit("Remove audio effect") { try $0.removeAudioEffect(effect.id, from: clip.id) }
                } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Remove \(effect.title)")
            }
            .buttonStyle(.plain)
            .background(Studio.header)
            if open {
                if let mood = effect.mood {
                    Menu { moods(effect) } label: {
                        Label("Change mood", systemImage: mood.symbol)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    Text(mood.summary).foregroundStyle(Studio.muted).padding(.horizontal, 8)
                }
                if effect.kind == .enhanceVoice {
                    VoiceMicPicker(model: model, clipID: clip.id, effect: effect)
                }
                let params = effect.kind.parameters
                if effect.kind == .mood {
                    sliders(params.filter { $0.key == "amount" }, effect)
                    DisclosureGroup {
                        sliders(params.filter { $0.key != "amount" }, effect)
                    } label: {
                        Text("More").frame(minHeight: 44)
                    }
                    .padding(.horizontal, 8)
                } else {
                    sliders(params, effect)
                }
            }
        }
        .background(Studio.card, in: .rect(cornerRadius: 6))
        .clipShape(.rect(cornerRadius: 6))
    }

    private func sliders(_ parameters: [EffectParameter], _ effect: AudioEffect) -> some View {
        ForEach(parameters, id: \.key) { parameter in
            AudioParameterControl(model: model, clip: clip, effect: effect, parameter: parameter)
                .padding(.horizontal, 8)
        }
    }
}

private struct AudioParameterControl: View {
    let model: EditorModel
    let clip: Clip
    let effect: AudioEffect
    let parameter: EffectParameter
    @State private var editing = false

    var body: some View {
        let track = KeyframeTrack.audio(effect, parameter)
        let animated = !track.keys(in: clip).isEmpty
        VStack(spacing: 0) {
            AnimatedReadout(clock: model.player.clock, rate: model.project.settings.frameRate, clip: clip,
                            animated: animated) { time in
                let value = track.value(in: clip, at: time)
                let label = value.formatted(.number.precision(.fractionLength(0...2))) + parameter.unit
                LabeledContent(parameter.title, value: label)
                Slider(value: Binding(get: { value }, set: { updated in
                    model.edit("Adjust \(effect.title)") {
                        try $0.setAudioEffectParameter(parameter.key, of: effect.id, in: clip.id, to: updated,
                                                       at: animated ? model.player.time : nil)
                    }
                }), in: parameter.range, onEditingChanged: edit)
                .frame(minHeight: 44)
                .accessibilityLabel(parameter.title)
                .accessibilityValue(label)
                .accessibilityIdentifier("audio.\(effect.kind.rawValue).\(parameter.key)")
                .disabled(animated && !(clip.start...clip.end).contains(time))
            }
            KeyframeControls(model: model, player: model.player, clip: clip, track: track, name: parameter.title)
        }
        .padding(.top, 6)
        .onDisappear { edit(false) }
    }

    private func edit(_ active: Bool) {
        guard editing != active else { return }
        editing = active
        if active {
            model.player.pause()
            model.beginDrag()
        } else {
            model.endDrag("Adjust \(effect.title)")
        }
    }
}
