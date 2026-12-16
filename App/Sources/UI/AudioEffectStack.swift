import EditorCore
import SwiftUI

struct AudioEffectStack: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    @State private var expanded: UUID?
    @State private var advancedMood: UUID?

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
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) { additions }
                VStack(spacing: 5) { additions }
            }
            .buttonStyle(.plain)
            .font(.caption.weight(.medium))
            ForEach(clip.audioEffects) { effect in
                card(effect)
            }
        }
        .onChange(of: clip.audioEffects.map(\.id), initial: true) { old, new in
            if old == new { expanded = new.last }
            else if let id = new.last(where: { !old.contains($0) }) { expanded = id }
        }
    }

    @ViewBuilder private var additions: some View {
        SoundMoodPicker(current: nil) { mood in
            model.player.pause()
            model.addSoundMood(mood, to: clip.id)
        }
        .padding(.horizontal, 6)
        .background(Studio.card)
        Menu {
            ForEach(AudioEffectKind.allCases.filter { $0 != .mood && $0 != .enhanceVoice }, id: \.self) { kind in
                Button(kind.title) {
                    model.player.pause()
                    model.edit("Add \(kind.title)") { _ = try $0.addAudioEffect(kind, to: clip.id) }
                }
            }
        } label: {
            Label("Add", systemImage: "plus")
                .padding(.horizontal, 6)
                .frame(minWidth: 54, maxWidth: .infinity, minHeight: 44)
                .background(Studio.card)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Add audio effect")
    }

    private func toggle(_ effect: AudioEffect) -> some View {
        let action = effect.enabled ? "Bypass" : "Enable"
        return Button {
            model.edit("\(action) \(effect.title)") {
                try $0.setAudioEffectEnabled(effect.id, in: clip.id, !effect.enabled)
            }
        } label: {
            Group {
                if effect.kind == .mood {
                    ViewThatFits(in: .horizontal) {
                        Label(action, systemImage: "power")
                        Text(action).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.caption.weight(.medium))
                } else {
                    Image(systemName: "power").font(.system(size: 15))
                }
            }
            .padding(.horizontal, 6)
            .foregroundStyle(effect.enabled ? Studio.sky : Studio.muted)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("\(action) \(effect.title)")
        .accessibilityValue(effect.enabled ? "Enabled" : "Bypassed")
        .accessibilityHint("Only changes this effect. Tap again or use Undo to switch back.")
    }

    private func disclosure(_ effect: AudioEffect, open: Bool) -> some View {
        Button { expanded = open ? nil : effect.id } label: {
            HStack(spacing: 4) {
                Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 11))
                Text(effect.title).font(.caption.bold()).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 5)
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(effect.title)
        .accessibilityValue(open ? "Expanded" : "Collapsed")
    }

    private func remove(_ effect: AudioEffect) -> some View {
        Button(role: .destructive) {
            model.edit("Remove audio effect") { try $0.removeAudioEffect(effect.id, from: clip.id) }
        } label: {
            Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("Remove \(effect.title)")
    }

    private func card(_ effect: AudioEffect) -> some View {
        let open = expanded == effect.id
        return VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    toggle(effect)
                    disclosure(effect, open: open)
                    remove(effect)
                }
                VStack(spacing: 0) {
                    disclosure(effect, open: open)
                    HStack(spacing: 0) {
                        toggle(effect)
                        Spacer(minLength: 0)
                        remove(effect)
                    }
                }
            }
            .buttonStyle(.plain)
            .background(Studio.header)
            if open {
                if let mood = effect.mood {
                    SoundMoodPicker(current: mood) { choice in
                        model.player.pause()
                        model.setSoundMood(choice, of: effect.id, in: clip.id)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Studio.sky)
                    Text(mood == .earRinging ? "Muffled sound with a high ring." : mood.summary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .foregroundStyle(Studio.muted).padding(.horizontal, 8)
                    Text(effect.enabled ? "Bypass to compare without this mood. Undo switches it back."
                                        : "This mood is off. Enable it to hear it again.")
                        .font(.caption).foregroundStyle(effect.enabled ? Studio.muted : Studio.gold)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8).padding(.top, 4)
                }
                if effect.kind == .enhanceVoice {
                    VoiceMicPicker(current: effect.voiceMic ?? .general) { mic in
                        model.setVoiceMic(mic, of: effect.id, in: clip.id)
                    }
                    .disabled(model.isDragging)
                }
                let params = effect.kind.parameters
                if effect.kind == .mood {
                    sliders(params.filter { $0.key == "amount" }, effect)
                    let advanced = advancedMood == effect.id
                    Button { advancedMood = advanced ? nil : effect.id } label: {
                        Label("More settings", systemImage: advanced ? "chevron.up" : "chevron.down")
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityValue(advanced ? "Expanded" : "Collapsed")
                    .accessibilityIdentifier("audio.mood.more")
                    if advanced { sliders(params.filter { $0.key != "amount" }, effect) }
                } else {
                    sliders(params, effect)
                }
            }
        }
        .background(Studio.card)
    }

    private func sliders(_ parameters: [EffectParameter], _ effect: AudioEffect) -> some View {
        ForEach(parameters, id: \.key) { parameter in
            AudioParameterControl(model: model, clip: clip, effect: effect, parameter: parameter)
        }
    }
}

private struct AudioParameterControl: View {
    let model: EditorModel
    let clip: Clip
    let effect: AudioEffect
    let parameter: EffectParameter

    var body: some View {
        let track = KeyframeTrack.audio(effect, parameter)
        let animated = !track.keys(in: clip).isEmpty
        VStack(spacing: 0) {
            AnimatedReadout(clock: model.player.clock, rate: model.project.settings.frameRate, clip: clip,
                            animated: animated) { time in
                let value = track.value(in: clip, at: time)
                let label = value.formatted(.number.precision(.fractionLength(0...2))) + parameter.unit
                let action = "Adjust \(effect.title)"
                let binding = Binding<Double>(get: { value }, set: { updated in
                    model.edit(action) {
                        try $0.setAudioEffectParameter(parameter.key, of: effect.id, in: clip.id, to: updated,
                                                       at: animated ? model.player.time : nil)
                    }
                })
                ViewThatFits(in: .horizontal) {
                    LabeledContent(parameter.title, value: label)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(parameter.title)
                        Text(label).foregroundStyle(Studio.muted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityHidden(true)
                InspectorSlider(model: model, label: parameter.title, reading: label, value: binding,
                                limits: parameter.range, action: action,
                                identifier: "audio.\(effect.kind.rawValue).\(parameter.key)")
                    .disabled(animated && !(clip.start...clip.end).contains(time))
            }
            .padding(.horizontal, 8)
            KeyframeControls(model: model, player: model.player, clip: clip, track: track, name: parameter.title)
        }
        .padding(.top, 6)
    }
}
