import EditorCore
import SwiftUI

struct VoiceOverPanel: View {
    @ObservedObject var model: EditorModel
    let close: () -> Void
    @State private var starting = false
    @State private var takes: [PendingVoiceOver] = []
    @State private var review: PendingVoiceOver?
    @State private var working = false
    @State private var issue: String?

    var body: some View {
        let recording = model.isRecordingVoiceOver
        let elapsed = model.voiceOverElapsed
        let rate = model.project.settings.frameRate
        let level = model.voiceOverLevel
        ScrollView {
            VStack(spacing: 12) {
                HStack {
                    Label(recording ? "Recording" : "Voice-over", systemImage: recording ? "record.circle" : "mic.fill")
                        .foregroundStyle(recording ? Color.red : Color.primary)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Text(rate.timecode(recording ? elapsed : model.player.time))
                        .monospacedDigit()
                        .accessibilityLabel(recording ? "Elapsed time" : "Start time")
                        .accessibilityValue(rate.timecode(recording ? elapsed : model.player.time))
                }
                .font(.headline)
                ProgressView(value: level, total: 1)
                    .tint(level > 0.9 ? Color.red : Color.mint)
                    .accessibilityLabel("Microphone level")
                    .accessibilityValue(level.formatted(.percent.precision(.fractionLength(0))))
                Label("Use headphones to keep playback out of the recording.", systemImage: "headphones")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if !recording && !starting {
                    ForEach(takes) { take in
                        Button { review = take } label: {
                            HStack {
                                Label("Unfinished take", systemImage: "waveform")
                                Spacer()
                                Text(take.receipt.date.formatted(date: .abbreviated, time: .shortened))
                                    .foregroundStyle(.secondary)
                            }
                            .font(.footnote)
                            .frame(minHeight: 44)
                        }
                        .disabled(working)
                        .accessibilityIdentifier("voiceOver.unfinished")
                    }
                    if let issue { Text(issue).font(.footnote).foregroundStyle(.orange) }
                }
                HStack(spacing: 12) {
                    Button {
                        if recording { model.cancelVoiceOver() }
                        close()
                    } label: {
                        Text(recording ? "Discard" : "Cancel").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(StudioButton())
                    .accessibilityHint(recording ? "Deletes this take." : "Returns to the timeline.")

                    Button {
                        if recording {
                            model.stopVoiceOver()
                            close()
                        } else {
                            starting = true
                        }
                    } label: {
                        Label(recording ? "Stop" : "Record", systemImage: recording ? "stop.fill" : "circle.fill")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .accessibilityHint(recording ? "Adds this take to the timeline." : "Records from the playhead.")
                    .disabled(recording && elapsed < EditorModel.shortestVoiceOver)
                }
                .disabled(starting || working)
            }
            .frame(maxWidth: 430)
            .padding()
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center)
        .background(Studio.panel)
        .task { takes = await model.unfinishedVoiceOvers() }
        .confirmationDialog("Unfinished voice-over", isPresented: Binding(
            get: { review != nil }, set: { if !$0 { review = nil } }
        ), titleVisibility: .visible, presenting: review) { take in
            Button("Recover to project bin") {
                working = true
                Task { @MainActor in
                    defer { working = false }
                    if await model.recoverVoiceOver(take) { close() }
                    else {
                        issue = "Couldn’t recover this take. It may be incomplete or already in the bin."
                        takes = await model.unfinishedVoiceOvers()
                    }
                }
            }
            Button("Delete this recording", role: .destructive) {
                if model.discardVoiceOver(take) { takes.removeAll { $0.id == take.id }; issue = nil }
                else if model.store.conflicts.protects(model.rootProject.id) {
                    issue = "Recording kept. Recover or discard the unsaved timeline in Projects first."
                } else if model.voiceOverInExport(take) {
                    issue = "Recording kept. Finish or cancel its exports and retry any failed queue save."
                } else { issue = "The recording changed or is in use. Nothing was deleted." }
            }
            Button("Later", role: .cancel) {}
        } message: { take in
            Text("Recorded \(take.receipt.date.formatted(date: .abbreviated, time: .shortened)). Recovery keeps the audio in this project without changing the timeline. Deleting it is permanent.")
        }
        .task(id: starting) { @MainActor in
            guard starting else { return }
            let started = await model.startVoiceOver()
            // Microphone permission can return after the editor has closed.
            if Task.isCancelled {
                if started { model.cancelVoiceOver() }
                return
            }
            starting = false
            if !started { close() }
        }
        .onChange(of: recording) { _, active in
            // The engine also stops for calls and audio route changes.
            if !active { close() }
        }
    }
}
