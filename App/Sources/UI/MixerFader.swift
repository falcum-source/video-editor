import EditorCore
import SwiftUI

struct MixerFader<StaticControl: View>: View {
    @ObservedObject var model: EditorModel
    let channel: String
    let strip: MixStrip
    let parameter: MixAutomationParameter
    let base: Double
    @ViewBuilder let control: () -> StaticControl
    @State private var editing = false

    var body: some View {
        let count = model.project.mixAutomation(parameter, of: strip).count
        HStack(spacing: 2) {
            Button { open() } label: {
                Image(systemName: count == 0 ? "diamond" : "diamond.fill")
                    .foregroundStyle(count == 0 ? Studio.sky : Studio.gold)
                    // Keep the diamond above 44 screen points in inset phone sheets.
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Automate \(channel) \(parameter.rawValue)")
            .accessibilityIdentifier("mixer.fader.\(channel).\(parameter.rawValue)")
            .accessibilityValue("\(count) keyframes")
            .disabled(model.isDragging)
            if count == 0 {
                control()
            } else {
                Button { open() } label: {
                    HStack {
                        Text(parameter.rawValue.capitalized)
                        Spacer()
                        Text(count == 1 ? "1 key" : "\(count) keys").foregroundStyle(Studio.gold)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .disabled(model.isDragging)
            }
        }
        .sheet(isPresented: $editing) {
            FaderAutomation(model: model, player: model.player, channel: channel,
                            strip: strip, parameter: parameter, base: base)
                .presentationDetents([.height(352), .large])
                .preferredColorScheme(.dark)
        }
    }

    private func open() {
        model.player.pause()
        editing = true
    }
}

private struct FaderAutomation: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var player: PlayerEngine
    let channel: String
    let strip: MixStrip
    let parameter: MixAutomationParameter
    let base: Double
    @Environment(\.dismiss) private var dismiss
    @State private var pass: MixerPass?
    @State private var clearing = false
    @State private var armed = false

    private var rate: FrameRate { model.project.settings.frameRate }
    private var volume: Bool { parameter == .volume }

    var body: some View {
        let keys = model.project.mixAutomation(parameter, of: strip)
        let at = rate.snap(player.time)
        let selected = keys.contains { $0.time == at }
        let value = pass?.points.last?.value ?? model.project.mixAutomationValue(parameter, strip: strip, at: at) ?? base
        VStack(spacing: 0) {
            HStack {
                Text("\(channel) · \(parameter.rawValue.capitalized)").font(.headline).lineLimit(1)
                Spacer()
                Button { player.togglePlay() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").frame(width: 44, height: 44)
                }
                .accessibilityLabel(player.isPlaying ? "Pause automation" : "Play automation")
                Button("Done") { dismiss() }.frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("mixer.fader.done")
            }
            .disabled(pass != nil)
            Divider()
            ScrollView {
                VStack(spacing: 0) {
                    MixerPlayhead(model: model, clock: player.clock, rate: rate, duration: model.project.duration)
                        .disabled(pass != nil || model.project.duration == .zero)
                    slider(value)
                    HStack(spacing: 4) {
                        jump(keys.last { $0.time < at }, forward: false)
                        Button {
                            if selected {
                                model.removeMixAutomation(parameter, strip: strip, at: at)
                            } else {
                                model.writeMixAutomation([(at, value)], parameter: parameter, strip: strip)
                            }
                        } label: {
                            Label(selected ? "Remove keyframe" : "Add keyframe",
                                  systemImage: selected ? "diamond.fill" : "diamond")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .accessibilityIdentifier("mixer.fader.key")
                        .disabled(player.isPlaying)
                        jump(keys.first { $0.time > at }, forward: true)
                    }
                    .disabled(pass != nil)
                    HStack {
                        Button { armed.toggle() } label: {
                            Label("Touch", systemImage: armed ? "record.circle.fill" : "record.circle")
                                .frame(minHeight: 44)
                        }
                        .foregroundStyle(armed ? Color.red : Studio.sky)
                        .accessibilityValue(armed ? "Armed" : "Off")
                        Spacer()
                        if !keys.isEmpty {
                            Button("Clear automation", role: .destructive) { clearing = true }
                                .frame(minHeight: 44)
                                .disabled(player.isPlaying)
                                .confirmationDialog("Restore the original fader setting?", isPresented: $clearing,
                                                    titleVisibility: .visible) {
                                    Button("Clear all keyframes", role: .destructive) {
                                        model.removeMixAutomation(parameter, strip: strip)
                                    }
                                }
                        }
                    }
                    .disabled(pass != nil)
                    Text(armed ? "Play and drag to record. Release to save the pass, then replay to hear it."
                               : "Adjust while paused to write a keyframe. Arm Touch to record during playback.")
                        .font(.footnote).foregroundStyle(Studio.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Studio.panel)
        .tint(Studio.sky)
        .interactiveDismissDisabled(pass != nil)
        .onChange(of: player.isPlaying) { _, playing in
            if !playing { finish() }
        }
        .onDisappear { finish() }
    }

    private func slider(_ value: Double) -> some View {
        let position = volume ? max(-60, Mixer.decibels(value)) : value
        let range = volume ? -60...Mixer.decibels(Mixer.volumeRange.upperBound) : Mixer.panRange
        let db = value == 0 ? "−∞ dB" : String(format: "%.1f dB", Mixer.decibels(value))
        let pan = abs(value) < 0.005 ? "Centre" : "\(value < 0 ? "L" : "R") \(Int((abs(value) * 100).rounded()))"
        return HStack {
            Slider(value: Binding(get: { position }, set: { next in
                let raw = volume ? (next <= -60 ? 0 : Mixer.gain(decibels: next)) : next
                if pass != nil {
                    pass?.record(raw, at: player.time)
                } else if !player.isPlaying {
                    model.writeMixAutomation([(player.time, raw)], parameter: parameter, strip: strip)
                }
            }), in: range, onEditingChanged: { active in
                if active { pass = MixerPass(rate: rate) }
                else { finish() }
            })
            .frame(minHeight: 44)
            .accessibilityLabel("\(channel) \(parameter.rawValue)")
            .accessibilityValue(volume ? db : pan)
            .accessibilityIdentifier("mixer.fader.value")
            .disabled(player.isPlaying && !armed)
            Text(volume ? db : pan).monospacedDigit().frame(minWidth: 72, alignment: .trailing)
        }
    }

    private func finish() {
        guard var completed = pass else { return }
        pass = nil
        guard let last = completed.points.last else { return }
        completed.record(last.value, at: player.time)
        player.pause()
        model.writeMixAutomation(completed.points, parameter: parameter, strip: strip)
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
