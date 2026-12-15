import EditorCore
import SwiftUI

struct AudioStreamSelection: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    @State private var confirmMerge = false

    var body: some View {
        let project = model.project
        if let item = project.mediaItem(clip.mediaID), item.audioStreamCount > 1,
           project.linkedClips(of: clip.id).contains(where: {
               $0.id != clip.id && $0.mediaID == clip.mediaID && project.playsOwnSound($0)
           }) {
            Text("Choosing a track already in use swaps the two streams. Merge keeps the top clip’s settings.")
                .font(.caption).foregroundStyle(Studio.muted)
        }
        if model.selectedClipIDs.count > 1 || clip.groupID != nil {
            let ids = model.selectedMultistreamClips
            if ids.count > 1 {
                Menu {
                    Button("Separate audio tracks") {
                        model.player.pause()
                        model.changeStreamLayout(.separate, clips: ids)
                    }
                    Button("Merge audio tracks") { confirmMerge = true }
                } label: {
                    Label("Audio layout for \(ids.count) clips", systemImage: "square.stack.3d.up")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .disabled(model.isDragging)
                .accessibilityIdentifier("clips.streamLayout")
                .confirmationDialog("Merge audio tracks for \(ids.count) clips?", isPresented: $confirmMerge,
                                    titleVisibility: .visible) {
                    Button("Merge audio tracks", role: .destructive) {
                        model.player.pause()
                        model.changeStreamLayout(.merged, clips: ids)
                    }
                } message: {
                    Text("Each recording keeps the top sound clip’s settings. The other linked sound clips are removed.")
                }
            }
        }
    }
}
