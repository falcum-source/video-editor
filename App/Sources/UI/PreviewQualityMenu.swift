import SwiftUI

struct PreviewQualityMenu: View {
    @ObservedObject var model: EditorModel
    @Binding var showStats: Bool
    let resolution: String?

    var body: some View {
        Menu {
            Section("Preview quality") {
                Picker("Preview quality", selection: $model.previewQuality) {
                    ForEach(PreviewQuality.allCases) { quality in
                        Text(quality.title).tag(quality)
                    }
                }
                .pickerStyle(.inline)
            }
            Toggle("Show playback stats", isOn: $showStats)
        } label: {
            if let resolution {
                HStack(spacing: 5) {
                    ViewThatFits(in: .horizontal) {
                        Text(resolution).foregroundStyle(.secondary)
                        Color.clear.frame(width: 0, height: 0)
                    }
                    Text(model.previewQuality == .auto ? "Auto" : model.previewQuality.title)
                    Image(systemName: "chevron.down")
                }
                .font(.caption.monospacedDigit())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            } else {
                Label("Preview quality", systemImage: "play.rectangle")
            }
        }
        .accessibilityLabel("Preview quality")
        .accessibilityValue(model.previewQuality.title)
        .accessibilityHint("Changes playback on this device. Export quality stays the same.")
    }
}

struct PlaybackStatsOverlay: View {
    let model: EditorModel
    @State private var latest: PlaybackStats?

    var body: some View {
        let stats = latest ?? model.playbackStats
        Group {
            if stats.framesDrawn == 0 {
                Text("Play to measure performance")
            } else {
                Text("\(stats.framesPerSecond, specifier: "%.1f") fps · \(stats.averageRenderMilliseconds, specifier: "%.1f") ms · \(stats.droppedFrames) dropped")
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityIdentifier("preview.stats")
        // The player publishes playhead changes every frame. Only refresh this label for new measurements.
        .onReceive(model.player.$stats) { latest = $0 }
    }
}
