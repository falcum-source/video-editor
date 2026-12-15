import EditorCore
import SwiftUI

struct EditorTransport: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var player: PlayerEngine

    var body: some View {
        let buttons = TransportButtons(model: model, playing: player.isPlaying,
                                       markers: MarkerBounds(model.project.markers, at: player.time))
        HStack(spacing: 0) {
            Text(model.project.settings.frameRate.timecode(player.time))
                .font(.system(.footnote, design: .monospaced).weight(.medium))
                .foregroundStyle(Studio.sky)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .frame(minWidth: 76)
                .accessibilityLabel("Playhead time")
                .accessibilityValue(model.project.settings.frameRate.timecode(player.time))
                .accessibilityIdentifier("editor.timecode")
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                buttons
                ScrollView(.horizontal, showsIndicators: false) { buttons }
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
    }
}

// Markers are sorted. Only the endpoints determine whether a jump is available.
// The model still finds the nearest marker at the moment of the tap.
private struct MarkerBounds: Equatable {
    let earlier: Time?
    let later: Time?

    init(_ markers: [Marker], at time: Time) {
        earlier = markers.first.flatMap { $0.time < time ? $0.time : nil }
        later = markers.last.flatMap { $0.time > time ? $0.time : nil }
    }
}

// Observe edits for undo, redo and project status, without subscribing to each playhead tick.
private struct TransportButtons: View {
    @ObservedObject var model: EditorModel
    let playing: Bool
    let markers: MarkerBounds
    private var player: PlayerEngine { model.player }

    var body: some View {
        HStack(spacing: 0) {
            Group {
                control("Go to start", "backward.end.fill") {
                    player.pause()
                    model.editorSeek(.zero)
                }
                if !model.project.markers.isEmpty { jump(forward: false) }
                control(playing ? "Pause" : "Play", playing ? "pause.fill" : "play.fill") {
                    if model.editorIsPlaying { player.pause() } else { model.editorPlay() }
                }
                .foregroundStyle(Studio.sky)
                .background(Studio.sky.opacity(0.10), in: Circle().inset(by: 3))
                .accessibilityIdentifier("editor.play")
                if !model.project.markers.isEmpty { jump(forward: true) }
            }
            .disabled(!model.isOpen || model.project.isEmpty)
            Spacer(minLength: 0)
            control("Undo", "arrow.uturn.backward", action: model.undo)
                .disabled(!model.canUndo)
            control("Redo", "arrow.uturn.forward", action: model.redo)
                .disabled(!model.canRedo)
        }
    }

    private func jump(forward: Bool) -> some View {
        let marker = forward ? markers.later : markers.earlier
        return control(forward ? "Next marker" : "Previous marker", forward ? "forward.end" : "backward.end") {
            player.pause()
            model.goToMarker(forward: forward)
        }
        .disabled(marker == nil)
        .foregroundStyle(Studio.gold)
    }

    private func control(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
    }
}
