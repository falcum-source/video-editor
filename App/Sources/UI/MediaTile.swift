import EditorCore
import SwiftUI

struct MediaTile: View {
    @ObservedObject var model: EditorModel
    let item: MediaItem
    @State private var thumbnail: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Color.black
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .overlay {
                    if let thumbnail {
                        Image(uiImage: thumbnail).resizable().scaledToFit()
                    } else {
                        Image(systemName: item.kind == .audio ? "waveform" : "photo.on.rectangle")
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if item.kind != .image {
                        Text(model.project.settings.frameRate.timecode(item.duration))
                            .font(.caption2.monospacedDigit())
                            .padding(3)
                            .background(.black.opacity(0.75))
                    }
                }
            Label(item.name, systemImage: "plus.circle")
                .lineLimit(1)
                .truncationMode(.middle)
                .font(.caption)
        }
        .contentShape(Rectangle())
        .task(id: model.isOpen) {
            guard model.isOpen, item.kind != .audio, thumbnail == nil else { return }
            model.timelineThumbnail(for: item, at: .zero) { thumbnail = $0 }
        }
    }
}
