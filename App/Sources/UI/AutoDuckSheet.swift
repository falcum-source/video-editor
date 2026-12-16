import EditorCore
import SwiftUI

struct AutoDuckSheet: View {
    @ObservedObject var model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var sources: [Track]
    @State private var dialogueID: UUID?
    @State private var musicID: UUID
    @State private var settings = DuckingSettings()
    @State private var busy = false
    @State private var task: Task<Void, Never>?
    @State private var problem: String?

    init(model: EditorModel, music: Track) {
        self.model = model
        _musicID = State(initialValue: music.id)
        let sources = Self.sourceTracks(in: model.project)
        _sources = State(initialValue: sources)
        _dialogueID = State(initialValue: sources.first { $0.id != music.id }?.id)
    }

    private static func sourceTracks(in project: Project) -> [Track] {
        // Linked video plays through its audio partner. Older timelines may play sound directly on V1.
        (project.audioTracks + project.videoTracks).filter { track in
            !project.mixPaths(for: track).isEmpty && track.clips.contains {
                $0.isEnabled && !$0.muted && project.playsOwnSound($0)
            }
        }
    }

    private var guidance: String? {
        guard let music = model.project.track(musicID), music.kind == .audio else {
            return "Choose an audio track for the music."
        }
        if music.locked { return "Unlock \(music.name) or choose a different music track." }
        guard sources.contains(where: { $0.id == musicID }) else {
            return "Add music to \(music.name) and check mute, solo and routing."
        }
        guard let dialogueID, dialogueID != musicID, sources.contains(where: { $0.id == dialogueID }) else {
            return "Put dialogue and music on separate tracks. Both need unmuted audio."
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    routing
                    VStack(spacing: 0) {
                        parameter("Lower music by", $settings.amount, 1...36, unit: "dB")
                        parameter("Dialogue threshold", $settings.threshold, -60...0, unit: "dBFS")
                        Text("Lower the threshold to catch quieter speech. Loud background sounds can trigger ducking too.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    VStack(spacing: 0) {
                        DuckEnvelope(settings: settings)
                        parameter("Attack · Fade down", milliseconds($settings.attack), 10...2000, step: 10, unit: "ms")
                        parameter("Hold · Wait after speech", milliseconds($settings.hold), 0...3000, step: 10, unit: "ms")
                        parameter("Release · Fade up", milliseconds($settings.release), 10...3000, step: 10, unit: "ms")
                    }
                    Button("Restore defaults") { settings = DuckingSettings() }
                        .frame(minHeight: 44)
                        .disabled(settings == DuckingSettings())
                }
                .font(.subheadline)
                .padding()
            }
            .disabled(busy)
            .safeAreaInset(edge: .bottom, spacing: 0) { footer }
            .navigationTitle("Auto duck")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { task?.cancel(); dismiss() }.frame(minHeight: 44)
                }
            }
        }
        .onDisappear { task?.cancel() }
        .tint(Color(red: 0.62, green: 0.82, blue: 1))
        .onChange(of: model.project) { _, project in sources = Self.sourceTracks(in: project) }
        .onChange(of: settings) { _, _ in problem = nil }
        .onChange(of: dialogueID) { _, _ in problem = nil }
        .onChange(of: musicID) { previous, new in
            problem = nil
            if dialogueID == new || dialogueID == nil {
                dialogueID = sources.first { $0.id == previous }?.id ?? sources.first { $0.id != new }?.id
            }
        }
    }

    private var routing: some View {
        VStack(spacing: 0) {
            LabeledContent("Music to lower") {
                Picker("Music to lower", selection: $musicID) {
                    ForEach(model.project.audioTracks) { track in
                        Text(track.name).tag(track.id)
                    }
                }
                .labelsHidden()
                .frame(minWidth: 44, minHeight: 44)
            }
            Divider()
            LabeledContent("Dialogue") {
                Picker("Dialogue", selection: $dialogueID) {
                    Text("Choose track").tag(nil as UUID?)
                    ForEach(sources) { track in
                        Text(track.name).tag(Optional(track.id)).disabled(track.id == musicID)
                    }
                }
                .labelsHidden()
                .frame(minWidth: 44, minHeight: 44)
            }
        }
        .pickerStyle(.menu)
        .padding(.horizontal, 12)
        .background(Color(red: 0.14, green: 0.16, blue: 0.20), in: .rect(cornerRadius: 6))
    }

    private func milliseconds(_ time: Binding<EditorCore.Time>) -> Binding<Double> {
        Binding(get: { time.wrappedValue.seconds * 1000 },
                set: { time.wrappedValue = EditorCore.Time(seconds: $0 / 1000) })
    }

    private func parameter(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>,
                           step: Double = 1, unit: String) -> some View {
        let reading = "\(Int(value.wrappedValue.rounded())) \(unit)"
        return VStack(spacing: 0) {
            LabeledContent(title) {
                Text(reading).font(.footnote.monospacedDigit()).foregroundStyle(.tint)
            }
            .accessibilityHidden(true)
            Slider(value: value, in: range, step: step)
                .frame(minHeight: 44)
                .accessibilityLabel(title)
                .accessibilityValue(reading)
        }
    }

    private var canApply: Bool {
        !busy && guidance == nil && model.isOpen && !model.isImporting && !model.isRecordingVoiceOver
    }

    private var footer: some View {
        VStack(spacing: 8) {
            if busy {
                ProgressView("Analysing dialogue…").frame(minHeight: 44)
            } else {
                if let note = guidance ?? problem {
                    Text(note).foregroundStyle(.orange)
                } else if model.isImporting {
                    Text("Wait for the media import to finish.")
                } else {
                    Text("This adds volume keyframes to the music. Undo before reapplying to avoid lowering it twice.")
                        .foregroundStyle(.secondary)
                }
                Button(action: apply) {
                    Text("Apply ducking").font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color(red: 0.62, green: 0.82, blue: 1), in: .rect(cornerRadius: 6))
                        .foregroundStyle(.black)
                }
                .buttonStyle(.plain)
                .opacity(canApply ? 1 : 0.4)
                .disabled(!canApply)
            }
        }
        .font(.footnote)
        .multilineTextAlignment(.center)
        .padding(.horizontal)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    private func apply() {
        guard canApply, let dialogueID, let before = model.project.track(musicID) else { return }
        busy = true
        problem = nil
        task = Task { @MainActor in
            defer { busy = false }
            let done = await model.autoDuck(dialogueTrack: dialogueID, musicTrack: before.id, settings: settings)
            guard !Task.isCancelled else { return }
            if !done {
                problem = model.message ?? "No speech detected. Check the dialogue track or lower the threshold."
                model.message = nil
            } else if before == model.project.track(before.id) {
                problem = "No music changed. Check that the music overlaps the dialogue."
            } else {
                dismiss()
            }
        }
    }
}

private struct DuckEnvelope: View {
    let settings: DuckingSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Example · Music level during one second of speech")
                .font(.caption).foregroundStyle(.secondary)
            Canvas { context, size in
                let attack = settings.attack.seconds
                let hold = settings.hold.seconds
                let release = settings.release.seconds
                let scale = size.width / CGFloat(1.6 + attack + hold + release)
                let start = CGFloat(0.3 + attack) * scale
                let low = 5 + (size.height - 10) * CGFloat(1 - settings.duckedGain)
                let band = CGRect(x: start, y: 0, width: scale, height: size.height)
                context.fill(Path(band), with: .color(.cyan.opacity(0.14)))
                var line = Path()
                line.move(to: CGPoint(x: 0, y: 5))
                line.addLine(to: CGPoint(x: 0.3 * scale, y: 5))
                line.addLine(to: CGPoint(x: start, y: low))
                line.addLine(to: CGPoint(x: start + CGFloat(1 + hold) * scale, y: low))
                line.addLine(to: CGPoint(x: size.width - 0.3 * scale, y: 5))
                line.addLine(to: CGPoint(x: size.width, y: 5))
                context.stroke(line, with: .color(.mint), lineWidth: 2)
            }
            .frame(height: 52)
            .background(.black.opacity(0.4), in: .rect(cornerRadius: 5))
        }
        .padding(.bottom, 12)
        .accessibilityHidden(true)
    }
}
