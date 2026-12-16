import EditorCore
import SwiftUI

extension AudioEffectKind {
    // Voice enhance is an older EQ and compressor, separate from the
    // microphone-specific speech cleanup offered by Enhance voice.
    var mixerTitle: String { self == .voiceEnhance ? "Voice EQ and compression" : title }
}

extension AudioEffect {
    var mixerTitle: String { mood?.title ?? kind.mixerTitle }
}

struct MixerInserts: View {
    @ObservedObject var model: EditorModel
    let strip: MixStrip
    let channel: String
    let accent: Color
    @State private var expanded: UUID?

    var body: some View {
        let inserts = model.project.mixEffects(strip)
        VStack(spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) { additions }
                VStack(spacing: 4) { additions }
            }
            .disabled(model.isDragging)
            ForEach(Array(inserts.enumerated()), id: \.element.id) { index, effect in
                heading(effect, index: index, count: inserts.count)
                if expanded == effect.id {
                    settings(effect)
                    ForEach(effect.kind.parameters, id: \.key) { parameter in
                        MixerParameter(model: model, channel: channel, strip: strip, effect: effect, parameter: parameter)
                    }
                }
            }
        }
        .onChange(of: inserts.map(\.id)) { old, new in
            // Follow an insert through moves. Undo may also restore a removed insert.
            if let added = new.last(where: { !old.contains($0) }) { expanded = added }
            else if let expanded, !new.contains(expanded) { self.expanded = nil }
        }
    }

    @ViewBuilder private var additions: some View {
        Menu {
            ForEach(AudioEffectKind.allCases.filter { $0 != .mood }, id: \.self) { kind in
                Button(kind.mixerTitle) {
                    if !model.isDragging { model.addMixEffect(kind, to: strip) }
                }
            }
        } label: {
            Label("Add effect", systemImage: "plus")
                .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("Add effect on \(channel)")
        .accessibilityIdentifier("mixer.insert.\(channel)")
        SoundMoodPicker(current: nil, channel: channel) { mood in
            guard !model.isDragging else { return }
            model.edit("Add \(mood.title) on \(channel)") { project in
                let insert = try project.addMixEffect(.mood, to: strip)
                try project.setMixMood(mood, of: insert.id, in: strip)
            }
        }
    }

    private func heading(_ effect: AudioEffect, index: Int, count: Int) -> some View {
        let name = effect.mixerTitle
        let open = expanded == effect.id
        let toggle = Button {
            guard !model.isDragging else { return }
            model.setMixEffectEnabled(effect.id, in: strip, !effect.enabled)
        } label: {
            Image(systemName: "power")
                .foregroundStyle(effect.enabled ? accent : Studio.muted)
                .overlay { if !effect.enabled { Image(systemName: "line.diagonal") } }
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("\(effect.enabled ? "Bypass" : "Enable") \(name) on \(channel)")
        .accessibilityValue("Insert \(index + 1), \(effect.enabled ? "enabled" : "bypassed")")
        .accessibilityHint("Changes only this insert and keeps its settings and order.")
        .accessibilityIdentifier("mixer.power.\(channel).\(index)")
        let disclosure = Button { expanded = open ? nil : effect.id } label: {
            HStack(spacing: 5) {
                Text("\(index + 1)").foregroundStyle(Studio.muted).monospacedDigit()
                Text(name).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: 11))
            }
            .padding(.horizontal, 4)
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(name)
        .accessibilityValue("\(channel), insert \(index + 1) of \(count), \(open ? "expanded" : "collapsed"), \(effect.enabled ? "enabled" : "bypassed")")
        .accessibilityIdentifier("mixer.effect.\(channel).\(index)")
        let menu = Menu {
            Button("Move earlier", systemImage: "arrow.up") {
                move(effect.id, by: -1)
            }.disabled(index == 0)
            Button("Move later", systemImage: "arrow.down") {
                move(effect.id, by: 1)
            }.disabled(index + 1 == count)
            Button("Remove effect", systemImage: "trash", role: .destructive) {
                if !model.isDragging { model.removeMixEffect(effect.id, from: strip) }
            }
        } label: {
            Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("\(name) insert options on \(channel)")
        .accessibilityValue("Insert \(index + 1) of \(count)")
        .accessibilityIdentifier("mixer.options.\(channel).\(index)")
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) { toggle; disclosure; menu }
            VStack(spacing: 0) {
                disclosure
                HStack(spacing: 0) { toggle; Spacer(minLength: 0); menu }
            }
        }
        .disabled(model.isDragging)
        .background(Studio.card)
    }

    private func move(_ id: UUID, by offset: Int) {
        let current = model.project.mixEffects(strip)
        guard !model.isDragging, let index = current.firstIndex(where: { $0.id == id }),
              current.indices.contains(index + offset) else { return }
        model.moveMixEffect(id, in: strip, to: index + offset)
    }

    private var bus: Bool {
        if case .track = strip { return false }
        return true
    }

    @ViewBuilder private func settings(_ effect: AudioEffect) -> some View {
        if !effect.enabled {
            Text("Bypassed. Enable this insert to hear your changes.")
                .foregroundStyle(Studio.gold).fixedSize(horizontal: false, vertical: true)
        }
        if let mood = effect.mood {
            SoundMoodPicker(current: mood, channel: channel) { choice in
                guard !model.isDragging else { return }
                model.edit("Change mood on \(channel)") {
                    try $0.setMixMood(choice, of: effect.id, in: strip)
                }
            }
            .disabled(model.isDragging)
            if mood == .earRinging {
                Text("Use Amount keyframes to fade the ring on this channel.").foregroundStyle(Studio.muted)
            }
        }
        if effect.kind == .enhanceVoice {
            VoiceMicPicker(current: effect.voiceMic ?? .general, channel: channel) { mic in
                guard !model.isDragging else { return }
                model.edit("Microphone profile on \(channel)") {
                    try $0.setMixVoiceMic(mic, of: effect.id, in: strip)
                }
            }
            .disabled(model.isDragging)
            Text("Profiles tune cleanup. Bypass removes the processing delay.").foregroundStyle(Studio.muted)
        }
        if bus && effect.kind == .limiter {
            Text("This limits each incoming track. Set a loudness target on export to limit the final mix.")
                .foregroundStyle(Studio.muted)
        } else if bus && (effect.kind == .voiceEnhance || effect.kind.learnsNoise) {
            Text("Processes each incoming track separately.").foregroundStyle(Studio.muted)
        }
    }
}
