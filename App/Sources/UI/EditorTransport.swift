import EditorCore
import SwiftUI

struct EditorTransport: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var player: PlayerEngine

    var body: some View {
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

    private var buttons: some View {
        HStack(spacing: 0) {
            Group {
                control("Go to start", "backward.end.fill") {
                    player.pause()
                    model.editorSeek(.zero)
                }
                if !model.project.markers.isEmpty { jump(forward: false) }
                control(model.editorIsPlaying ? "Pause" : "Play", model.editorIsPlaying ? "pause.fill" : "play.fill") {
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
        let marker = forward ? model.project.marker(after: player.time) : model.project.marker(before: player.time)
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
