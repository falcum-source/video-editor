import EditorCore
import SwiftUI

struct EditorTransport: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var player: PlayerEngine

    var body: some View {
        HStack(spacing: 0) {
            Text(model.project.settings.frameRate.timecode(player.time))
                .font(.system(.callout, design: .monospaced).weight(.medium))
                .foregroundStyle(Color.accentColor)
                .lineLimit(1)
                .minimumScaleFactor(0.65)
                .accessibilityLabel("Playhead time")
                .accessibilityValue(model.project.settings.frameRate.timecode(player.time))
                .accessibilityIdentifier("editor.timecode")
            Spacer(minLength: 0)
            Group {
                control("Go to start", "backward.end.fill") {
                    player.pause()
                    model.editorSeek(.zero)
                }
                control(model.editorIsPlaying ? "Pause" : "Play", model.editorIsPlaying ? "pause.fill" : "play.fill") {
                    if model.editorIsPlaying { player.pause() } else { model.editorPlay() }
                }
                .foregroundStyle(Color.accentColor)
                .accessibilityIdentifier("editor.play")
            }
            .disabled(!model.isOpen || model.project.isEmpty)
            Spacer(minLength: 0)
            control("Undo", "arrow.uturn.backward", action: model.undo)
                .disabled(!model.canUndo)
            control("Redo", "arrow.uturn.forward", action: model.redo)
                .disabled(!model.canRedo)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
    }

    private func control(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
    }
}

extension EditorModel {
    // NEEDS ENGINE: Read playback state and control playback through the observable player.
    var editorIsPlaying: Bool { false }
    func editorPlay() { message = "Playback is unavailable." }
    func editorSeek(_ time: EditorCore.Time) { message = "Seeking is unavailable." }
}
