import EditorCore
import SwiftUI

struct VoiceOverPanel: View {
    @ObservedObject var model: EditorModel
    let close: () -> Void
    @State private var starting = false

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
                HStack(spacing: 12) {
                    Button {
                        if recording { model.cancelVoiceOver() }
                        close()
                    } label: {
                        Text(recording ? "Discard" : "Cancel").frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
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
                .disabled(starting)
            }
            .frame(maxWidth: 430)
            .padding()
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center)
        .background(Color(uiColor: .secondarySystemBackground))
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
