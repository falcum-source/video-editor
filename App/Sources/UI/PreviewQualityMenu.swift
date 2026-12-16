import Combine
import EditorCore
import SwiftUI

struct PreviewQualityMenu: View {
    @ObservedObject var model: EditorModel
    @Binding var showStats: Bool
    @Binding var guides: Set<ProgramGuide>
    let resolution: String?
    let inspection: ProgramInspection
    var zoomInMenu = false
    var compareInMenu = false

    private var vertical: Bool { model.project.settings.height > model.project.settings.width }
    private var site: SocialPlatform? { vertical ? inspection.platform : nil }

    private var summary: String {
        var items = [model.previewQuality.title] + ProgramGuide.allCases.filter(guides.contains).map(\.rawValue)
        if let site { items.append(site.title) }
        if zoomInMenu, let zoom = inspection.zoom { items.append(ProgramPosition(zoom: zoom).title) }
        if compareInMenu, let choice = inspection.comparison.choice { items.append(choice.mode.rawValue) }
        return items.joined(separator: ", ")
    }

    private func enabled(_ guide: ProgramGuide) -> Binding<Bool> {
        Binding(get: { guides.contains(guide) }, set: { on in
            if on { guides.insert(guide) }
            else { guides.remove(guide) }
        })
    }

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
                if zoomInMenu {
                    ProgramZoomMenu(view: inspection, nested: true)
                        .disabled(!model.isOpen || model.project.isEmpty || model.isDragging)
                }
                if compareInMenu {
                    ProgramComparisonMenu(model: model, inspection: inspection, nested: true)
                        .disabled(!model.isOpen || model.project.isEmpty || model.isDragging)
                }
                Menu("View guides", systemImage: "viewfinder") {
                    ForEach(ProgramGuide.allCases, id: \.self) { guide in
                        Toggle(guide.rawValue, isOn: enabled(guide))
                    }
                    if vertical {
                        Menu("Social safe zones", systemImage: "rectangle.portrait") {
                            Section {
                                Picker("Social safe zones", selection: Binding(
                                    get: { inspection.platform },
                                    set: { inspection.platform = $0 }
                                )) {
                                    Text("None").tag(nil as SocialPlatform?)
                                    ForEach(SocialPlatform.allCases.filter(\.isVertical)) { platform in
                                        Text(platform.title).tag(Optional(platform))
                                    }
                                }
                                .pickerStyle(.inline)
                            } footer: {
                                Text("Orange estimates where the app covers a vertical video.")
                            }
                        }
                    }
                    Divider()
                    Button("Hide all guides") {
                        guides.removeAll()
                        inspection.platform = nil
                    }
                    .disabled(guides.isEmpty && inspection.platform == nil)
                }
                .menuOrder(.fixed)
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
                    Image(systemName: guides.isEmpty && site == nil ? "chevron.down" : "viewfinder")
                }
                .font(.caption.monospacedDigit())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            } else {
                if zoomInMenu, let zoom = inspection.zoom {
                    Text(verbatim: ProgramPosition(zoom: zoom).title)
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                } else {
                    Label("Preview quality", systemImage: guides.isEmpty && site == nil ? "play.rectangle" : "viewfinder")
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
            }
        }
        .accessibilityLabel("Preview quality")
        .accessibilityValue(summary)
        .accessibilityHint("Choose preview quality, playback stats and guides. These settings do not affect export.")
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
