import EditorCore
import SwiftUI

struct BeatControls: View {
    @ObservedObject var model: EditorModel
    let sound: Clip
    @ObservedObject var progress: AudioAnalysisProgress
    @State private var tools = false
    @State private var clearing = false

    var body: some View {
        let grid = model.beatGrid(of: sound.mediaID)
        VStack(alignment: .leading, spacing: 4) {
            StreamPicker(model: model, clip: sound) {}
            AudioStreamSelection(model: model, clip: sound)
            Toggle(isOn: $model.snapToBeats) {
                Label("Snap to beats", systemImage: "metronome")
            }
            .frame(minHeight: 44)
            .accessibilityHint("Snap dragged clips and trims to detected beats on other clips.")
            .accessibilityIdentifier("beats.snap")
            if let job = progress.job {
                HStack {
                    ProgressView(job.title, value: progress.fraction)
                    Button { model.cancelAudioAnalysis() } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Cancel audio analysis")
                }
            } else if let grid {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(grid.bpm.formatted(.number.precision(.fractionLength(0...1)))) BPM")
                            .fontWeight(.semibold)
                        Text("\(grid.confidence.formatted(.percent.precision(.fractionLength(0)))) confidence")
                            .foregroundStyle(.secondary)
                    }
                    .monospacedDigit()
                    Spacer(minLength: 0)
                    Menu {
                        Button("Mark every beat") { model.addBeatMarkers(clipID: sound.id) }
                        Button("Mark downbeats") { model.addBeatMarkers(clipID: sound.id, downbeatsOnly: true) }
                        Button("Detect again", action: detect)
                        Button("Clear beats", role: .destructive) { clearing = true }
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Beat options")
                    .confirmationDialog("Clear beats for every clip using this media?", isPresented: $clearing,
                                        titleVisibility: .visible) {
                        Button("Clear beats", role: .destructive) { model.clearBeats(mediaID: sound.mediaID) }
                        Button("Cancel", role: .cancel) {}
                    }
                }
            } else {
                Button(action: detect) {
                    Label("Detect beats", systemImage: "waveform")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("beats.detect")
            }
            Button {
                model.player.pause()
                tools = true
            } label: {
                Label("Beat cuts", systemImage: "scissors")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .accessibilityIdentifier("beats.tools")
            .disabled(progress.isRunning || model.isDragging)
            .popover(isPresented: $tools) {
                BeatCutPanel(model: model, source: sound, progress: progress)
                    .frame(idealWidth: 350, idealHeight: 408)
                    .presentationCompactAdaptation(.sheet)
                    .presentationDetents([.height(408), .large])
                    .preferredColorScheme(.dark)
            }
        }
        .font(.footnote)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Color(red: 0.137, green: 0.153, blue: 0.196), in: RoundedRectangle(cornerRadius: 5))
    }

    private func detect() {
        guard !progress.isRunning, !model.isDragging else { return }
        model.player.pause()
        Task { @MainActor in
            await model.detectBeats(clipID: sound.id)
        }
    }
}
