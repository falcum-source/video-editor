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
    @State private var reading = PlaybackReadout()

    var body: some View {
        Text(verbatim: reading.text)
            .font(.caption2.monospacedDigit())
            .lineLimit(2)
            .minimumScaleFactor(0.7)
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 5))
            .accessibilityLabel(reading.spoken)
            .accessibilityIdentifier("preview.stats")
            // Subscribe to the measurement window, not the player's frame-by-frame time updates.
            .onReceive(model.player.$stats) { reading = PlaybackReadout($0) }
    }
}

private struct PlaybackReadout {
    let text: String
    let spoken: String

    init(_ stats: PlaybackStats = PlaybackStats()) {
        guard stats.framesDrawn > 0 else {
            text = "Play to measure performance"
            spoken = text
            return
        }

        let fps = stats.framesPerSecond.formatted(.number.precision(.fractionLength(1)))
        let target = stats.targetFramesPerSecond > 0
            ? stats.targetFramesPerSecond.formatted(.number.precision(.fractionLength(0...2))) : nil
        let average = stats.averageRenderMilliseconds.formatted(.number.precision(.fractionLength(1)))
        let peak = stats.slowestRenderMilliseconds.formatted(.number.precision(.fractionLength(1)))
        let drops = stats.droppedFrames.formatted()

        let rate = target.map { "\(fps) / \($0) fps" } ?? "\(fps) fps"
        text = "\(rate) · \(drops) dropped\n\(average) ms avg · \(peak) ms peak"
        let goal = target.map { "target \($0) frames per second" } ?? "target unavailable"
        spoken = "\(fps) frames per second, \(goal). Average \(average) milliseconds, " +
            "slowest \(peak) milliseconds. Dropped frames in total, \(drops)."
    }
}
