import Combine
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
            Section {
                Toggle("Show playback stats", isOn: $showStats)
            } header: {
                Text("Playback")
            } footer: {
                Text("Automatic adjusts to keep playback smooth. Pause to apply a new setting. Export quality stays the same.")
            }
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
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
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
    @State private var size: CGSize?
    @State private var state = PerformanceState()

    private var quality: String {
        let dimensions = size.map { "\(Int($0.width))×\(Int($0.height)) · " } ?? ""
        let reason = state.backgroundWorkPaused || (state.isAutomatic && state.level > 0)
            ? " · " + state.adjustmentReason : ""
        let mode = model.previewQuality == .auto ? "Auto" : model.previewQuality.title
        return dimensions + mode + reason
    }

    var body: some View {
        Text(verbatim: reading.text + "\n" + quality)
            .font(.caption2.monospacedDigit())
            .lineLimit(3)
            .minimumScaleFactor(0.7)
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 5))
            .accessibilityLabel(reading.spoken + " Preview " + quality)
            .accessibilityIdentifier("preview.stats")
            // Subscribe to the measurement window, not the player's frame-by-frame time updates.
            .onReceive(model.player.$stats) {
                let latest = PlaybackReadout($0)
                if latest != reading { reading = latest }
            }
            .onReceive(model.player.$drawingSize.receive(on: DispatchQueue.main)) { if size != $0 { size = $0 } }
            .onReceive(model.performance.$state) { if state != $0 { state = $0 } }
    }
}

private struct PlaybackReadout: Equatable {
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
