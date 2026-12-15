import EditorCore
import SwiftUI

/// The input is the actual sound clip, including when a linked picture is selected.
struct AudioRepairControls: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var progress: LoudnessProgress
    let clip: Clip
    @Binding var expanded: UUID?
    @State private var open = false
    @State private var learning = false
    @State private var target = LoudnessTarget.podcast
    @State private var report: LoudnessReport?
    @State private var status: String?

    private var receiver: AudioEffect? { clip.audioEffects.first { $0.kind.learnsNoise } }
    private var busy: Bool { progress.isMeasuring || learning || model.isDragging }

    var body: some View {
        VStack(spacing: 4) {
            Button {
                open.toggle()
            } label: {
                HStack {
                    Label("Repair & loudness", systemImage: "waveform.path.ecg")
                    Spacer(minLength: 0)
                    Image(systemName: open ? "chevron.up" : "chevron.down")
                }
                .frame(minHeight: 44)
            }
            .accessibilityIdentifier("audio.repair")
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            .buttonStyle(StudioButton(emphasized: open))
            if open {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        noiseMenu
                        repairMenu
                    }
                    .buttonStyle(StudioButton())
                    .disabled(busy)
                    Text(noiseHint)
                        .foregroundStyle(Studio.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Divider()
                    levelTarget
                    if let report { reading(report) }
                    HStack(spacing: 5) {
                        Button { measure() } label: {
                            Text("Measure").frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .accessibilityIdentifier("audio.measure")
                        Menu {
                            Button("Normalize this clip") { normalize(selection: false) }
                            Button("Level selected voices") { normalize(selection: true) }
                                .disabled(!model.project.voiceClips(for: model.selectedIDs).contains(clip.id))
                        } label: {
                            Label("Level", systemImage: "slider.horizontal.3")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                        .accessibilityIdentifier("audio.level")
                    }
                    .buttonStyle(StudioButton())
                    .disabled(busy || clip.muted)
                    if let status {
                        Text(status).foregroundStyle(Studio.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(.caption)
                .padding(8)
                .background(Studio.canvas, in: .rect(cornerRadius: 6))
            }
            if learning {
                ProgressView("Learning noise…").frame(minHeight: 44)
            } else if progress.isMeasuring {
                HStack {
                    ProgressView(value: progress.fraction).accessibilityLabel("Measuring loudness")
                    Button("Cancel") { progress.cancel() }
                        .buttonStyle(StudioButton())
                }
            }
        }
        .onChange(of: clip) { _, _ in
            report = nil
            status = nil
        }
    }

    private var noiseHint: String {
        if clip.audioStream == Clip.allAudioStreams {
            return "Choose one audio stream to learn its background noise."
        }
        if let receiver, receiver.noiseProfile != nil {
            return "Noise profile · \(receiver.title)" + (receiver.enabled ? "" : " (bypassed)")
        }
        return "Mark at least 0.1 s of room tone or let the app find a quiet part."
    }

    private var markedNoise: TimeRange? {
        guard let marks = model.markedRange else { return nil }
        let start = max(marks.start, clip.start)
        let end = min(marks.end, clip.end)
        guard end > start else { return nil }
        let a = clip.sourceTime(at: start), b = clip.sourceTime(at: end)
        guard max(a, b) - min(a, b) >= Time(seconds: 0.1) else { return nil }
        return TimeRange(start: start, end: end)
    }

    private var noiseMenu: some View {
        Menu {
            Section(receiver?.title ?? "Add noise reduction") {
                Button("Learn automatically") { learn(nil) }
                    .disabled(clip.audioStream == Clip.allAudioStreams)
                Button("Learn between marks") { if let marks = markedNoise { learn(marks) } }
                    .disabled(clip.audioStream == Clip.allAudioStreams || markedNoise == nil)
            }
            ForEach(clip.audioEffects.filter { $0.noiseProfile != nil }) { effect in
                Button("Clear profile · \(effect.title)", role: .destructive) {
                    model.player.pause()
                    model.edit("Clear noise profile") {
                        try $0.setNoiseProfile(nil, of: effect.id, in: clip.id)
                    }
                }
            }
        } label: {
            Label("Noise", systemImage: "waveform").frame(maxWidth: .infinity, minHeight: 44)
        }
        .accessibilityIdentifier("audio.noise")
    }

    private var repairMenu: some View {
        Menu {
            ForEach([AudioEffectKind.deHum, .deEss, .highPass, .noiseGate, .limiter], id: \.self) { kind in
                let existing = clip.audioEffects.first { $0.kind == kind }
                Button {
                    model.player.pause()
                    if let existing {
                        expanded = existing.id
                    } else {
                        model.edit("Add \(kind.title)") { _ = try $0.addAudioEffect(kind, to: clip.id) }
                    }
                } label: {
                    Label(kind.title, systemImage: existing == nil ? "plus" : "slider.horizontal.3")
                }
            }
        } label: {
            Label("Repair", systemImage: "bandage").frame(maxWidth: .infinity, minHeight: 44)
        }
        .accessibilityIdentifier("audio.restore")
    }

    private var levelTarget: some View {
        Menu {
            Picker("Target loudness", selection: $target) {
                ForEach(LoudnessTarget.presets, id: \.self) { Text($0.title).tag($0) }
            }
        } label: {
            HStack {
                Text("Target").foregroundStyle(Studio.muted)
                Spacer(minLength: 0)
                Text("\(Int(target.lufs)) LUFS").monospacedDigit()
                Image(systemName: "chevron.up.chevron.down")
            }
            .foregroundStyle(Studio.sky)
            .frame(minHeight: 44)
        }
        .disabled(busy)
        .accessibilityIdentifier("audio.loudnessTarget")
    }

    @ViewBuilder private func reading(_ value: LoudnessReport) -> some View {
        if let integrated = value.integrated {
            LabeledContent("Integrated", value: number(integrated) + " LUFS")
            LabeledContent("Range", value: number(value.loudnessRange) + " LU")
            if let peak = value.truePeak {
                LabeledContent("True peak", value: number(peak) + " dBTP")
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("audio.truePeak")
                    .foregroundStyle(peak > LoudnessTarget.truePeakCeiling ? Studio.gold : Studio.mint)
                if peak + target.lufs - integrated > LoudnessTarget.truePeakCeiling {
                    Text("Normalizing could exceed −1 dBTP. Check the mix before export.")
                        .foregroundStyle(Studio.gold)
                }
            }
        } else {
            Text("No measurable speech or sound. Check the clip and its volume.")
        }
    }

    private func number(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(1)))
    }

    private func learn(_ range: TimeRange?) {
        guard !busy else { return }
        learning = true
        status = nil
        model.player.pause()
        Task { @MainActor in
            defer { learning = false }
            if await model.learnNoiseProfile(clipID: clip.id, range: range) {
                expanded = model.project.clip(clip.id)?.audioEffects.first { $0.kind.learnsNoise }?.id
            }
        }
    }

    private func measure() {
        guard !busy else { return }
        model.player.pause()
        status = nil
        report = nil
        Task { @MainActor in
            let value = await model.measureLoudness(scope: .clip(clip.id))
            guard !progress.isCancelled, model.project.clip(clip.id) == clip else { return }
            report = value
        }
    }

    private func normalize(selection: Bool) {
        guard !busy else { return }
        model.player.pause()
        report = nil
        status = nil
        Task { @MainActor in
            let changed: Bool
            if selection {
                changed = await model.makeVoiceLevel(target: target.lufs)
            } else {
                changed = await model.normalizeLoudness(target: target, scope: .clip(clip.id))
            }
            if !changed && !progress.isCancelled && model.message == nil {
                status = "No level adjustment needed or no measurable audio."
            }
        }
    }
}
