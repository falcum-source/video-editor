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
    @State private var touch = MixerTouch()
    @State private var clearing = false
    @State private var armed = false

    private var rate: FrameRate { model.project.settings.frameRate }
    private var volume: Bool { parameter == .volume }

    var body: some View {
        let keys = model.project.mixAutomation(parameter, of: strip)
        let at = rate.snap(player.time)
        let navigation = MixerKeyframeNavigation(keys, at: at, rate: rate, duration: model.project.duration)
        let selected = navigation.current?.time == at
        let silent = volume && (keys.isEmpty ? base == 0 : keys.allSatisfy { $0.value == 0 })
        let pass = touch.pass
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
                        jump(navigation.previous, forward: false)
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
                        jump(navigation.next, forward: true)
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
                    if navigation.beyondEnd {
                        Text("Extend the timeline to reach later keyframes.")
                            .font(.footnote).foregroundStyle(Studio.gold)
                    }
                    Text(instructions(silent: silent))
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
        .onChange(of: at) { previous, current in
            // End a stationary hold on the previous lap, even if the
            // fader's only movement was at the start of the loop.
            if previous > current, touch.pass?.points.last != nil {
                finishPass(at: previous)
            }
        }
        .onChange(of: strip) { _, _ in touch.cancel() }
        .onChange(of: parameter) { _, _ in touch.cancel() }
        .onDisappear { touch.cancel() }
    }

    private func instructions(silent: Bool) -> String {
        if !armed { return "Adjust while paused to write a keyframe. Arm Touch to record during playback." }
        if silent { return "This fader stays at zero. Write a nonzero key while paused to hear live changes." }
        return "Play and drag to hear changes on active routes. Release to save the pass."
    }

    private func slider(_ value: Double) -> some View {
        let position = volume ? max(-60, Mixer.decibels(value)) : value
        let range = volume ? -60...Mixer.decibels(Mixer.volumeRange.upperBound) : Mixer.panRange
        let db = value == 0 ? "−∞ dB" : String(format: "%.1f dB", Mixer.decibels(value))
        let pan = abs(value) < 0.005 ? "Centre" : "\(value < 0 ? "L" : "R") \(Int((abs(value) * 100).rounded()))"
        let binding = Binding<Double>(get: { position }, set: { next in
            let raw = volume ? (next <= -60 ? 0 : Mixer.gain(decibels: next)) : next
            touch.record(raw, at: player.time)
        })
        let recording = InspectorSlider.Recording(begin: {
            touch.begin(rate: rate, strip: strip, parameter: parameter,
                        monitor: armed && player.isPlaying ? model.audioMeters.bus.monitor : nil)
        }, finish: finish, cancel: { touch.cancel() })
        return HStack {
            InspectorSlider(model: model, label: "\(channel) \(parameter.rawValue)", reading: volume ? db : pan,
                            value: binding, limits: range, identifier: "mixer.fader.value", recording: recording)
                .disabled(player.isPlaying && !armed)
            Text(volume ? db : pan).monospacedDigit().frame(minWidth: 72, alignment: .trailing)
        }
    }

    private func finish() { finishPass(at: player.time) }

    private func finishPass(at time: Time) {
        guard let points = touch.finish(at: time, strip: strip, parameter: parameter) else { return }
        player.pause()
        model.writeMixAutomation(points, parameter: parameter, strip: strip)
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
