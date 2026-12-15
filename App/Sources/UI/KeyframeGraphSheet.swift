import EditorCore
import SwiftUI

struct KeyframeGraphSheet: View {
    @ObservedObject var model: EditorModel
    let clipID: UUID
    let property: KeyframedProperty
    let name: String
    @Environment(\.dismiss) private var dismiss
    @State private var speed = false
    @State private var selection: EditorCore.Time?
    @State private var feedback = ""

    private let sky = Color(red: 0.53, green: 0.78, blue: 1)

    var body: some View {
        VStack(spacing: 4) {
            header
            if let clip = model.project.clip(clipID) {
                if clip.keyframes.followsMotionPath &&
                    model.allKeyframeTimes(property, of: clipID).count > clip.keyframes.x.count {
                    // NEEDS ENGINE: graphSamples currently indexes Position X for every property on a path.
                    unavailable("This graph is unavailable while the clip follows a motion path.")
                } else if let graph = model.keyframeGraph(property, of: clipID, range: clip.range) {
                    editor(graph, range: clip.range)
                } else {
                    unavailable("This setting is no longer available.")
                }
            } else {
                unavailable("This clip is no longer available.")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(red: 0.11, green: 0.12, blue: 0.15))
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
        .task(id: feedback) {
            guard !feedback.isEmpty else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { feedback = "" }
        }
    }

    private func unavailable(_ message: String) -> some View {
        Text(message)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var header: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Keyframe graph").font(.subheadline.bold()).minimumScaleFactor(0.75)
                Text(name).font(.caption).foregroundStyle(sky)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                mode(false)
                mode(true)
            }
            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            Button { dismiss() } label: {
                Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Close keyframe graph")
        }
    }

    private func mode(_ showSpeed: Bool) -> some View {
        let active = speed == showSpeed
        return Button { speed = showSpeed } label: {
            Text(showSpeed ? "Speed" : "Value")
                .font(.caption.bold())
                .foregroundStyle(active ? sky : .white)
                .frame(minWidth: 56, minHeight: 44)
                .background(sky.opacity(active ? 0.19 : 0), in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier(showSpeed ? "keyframe.graph.speed" : "keyframe.graph.value")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func editor(_ graph: KeyframeGraph, range: EditorCore.TimeRange) -> some View {
        // Trimmed and reversed clips can have hidden keys or keys in reverse timeline order.
        let keys = graph.keyframes.filter { (range.start...range.end).contains($0.time) }.sorted { $0.time < $1.time }
        let key = keys.first { $0.time == selection }
        let cursor = selection ?? model.player.time
        return VStack(spacing: 4) {
            KeyframeGraphPlot(model: model, clipID: clipID, property: property, range: range,
                              graph: graph, speed: speed, selection: $selection)
                .frame(maxWidth: .infinity, minHeight: 130, maxHeight: .infinity)
                .background(.black.opacity(0.26), in: RoundedRectangle(cornerRadius: 6))
            readout(graph, key: key)
            HStack(spacing: 0) {
                arrow(keys.last { $0.time < cursor }, forward: false)
                arrow(keys.first { $0.time > cursor }, forward: true)
                interpolation(key)
                Button {
                    guard let key else { return }
                    let copied = model.copyKeyframes(property, of: clipID, at: [key.time])
                    feedback = copied ? "Copied. Tap the graph to choose where to paste." : "Couldn’t copy this keyframe."
                } label: {
                    icon("doc.on.doc")
                }
                .accessibilityLabel("Copy keyframe")
                .disabled(key == nil)
                Button {
                    if let time = model.pasteKeyframes(into: property, of: clipID, at: model.player.time)?.first {
                        selection = time
                        feedback = "Pasted at the playhead."
                    } else {
                        feedback = "Couldn’t paste. Tap inside the clip and check the track lock."
                    }
                } label: {
                    icon("doc.on.clipboard")
                }
                .accessibilityLabel("Paste keyframe")
                .accessibilityHint("Replaces any keyframe at the playhead")
                .disabled(!model.canPasteKeyframes)
            }
            .foregroundStyle(sky)
        }
        .onAppear {
            let time = model.player.time
            selection = keys.min { abs(($0.time - time).flicks) < abs(($1.time - time).flicks) }?.time
        }
    }

    private func readout(_ graph: KeyframeGraph, key: KeyframeGraphKey?) -> some View {
        HStack(spacing: 8) {
            if !feedback.isEmpty {
                Text(feedback).foregroundStyle(sky)
            } else if let key {
                Text(model.project.settings.frameRate.timecode(key.time)).foregroundStyle(sky)
                if graph.showsPathDistance { Text("Along path") }
                Spacer(minLength: 0)
                if speed, let sample = graph.samples.first(where: { $0.time == key.time }) {
                    Text("\(sample.speed.formatted(.number.precision(.fractionLength(0...3)))) /s")
                } else {
                    Text(key.value.formatted(.number.precision(.fractionLength(0...3))))
                }
            } else {
                Text("Select a keyframe to edit its curve.")
            }
        }
        .font(.caption.monospacedDigit())
        .frame(minHeight: 22)
    }

    private func arrow(_ key: KeyframeGraphKey?, forward: Bool) -> some View {
        Button {
            guard let key else { return }
            selection = key.time
            model.editorSeek(model.project.settings.frameRate.snap(key.time))
            feedback = ""
        } label: {
            icon(forward ? "chevron.right" : "chevron.left")
        }
        .accessibilityLabel(forward ? "Next keyframe" : "Previous keyframe")
        .disabled(key == nil)
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol).frame(width: 44, height: 44).contentShape(Rectangle())
    }

    private func interpolation(_ key: KeyframeGraphKey?) -> some View {
        let title = key?.interpolation?.title ?? (key == nil ? "Interpolation" : "Custom")
        return Menu {
            ForEach(KeyframeInterpolation.allCases, id: \.self) { style in
                Button {
                    guard let key else { return }
                    let changed = model.setKeyframeInterpolation(style, property, of: clipID, at: [key.time])
                    feedback = changed ? "" : "Couldn’t change interpolation. Check the track lock."
                } label: {
                    if key?.interpolation == style {
                        Label(style.title, systemImage: "checkmark")
                    } else {
                        Text(style.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(title).lineLimit(1).minimumScaleFactor(0.7)
                Image(systemName: "chevron.down")
            }
            .font(.caption.bold())
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(sky.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
        }
        .accessibilityLabel("Interpolation")
        .accessibilityValue(title)
        .accessibilityIdentifier("keyframe.graph.interpolation")
        .disabled(key == nil)
    }
}
