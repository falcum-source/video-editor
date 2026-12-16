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
                    if item.kind == .title {
                        Image(systemName: "textformat").foregroundStyle(.purple)
                    } else if item.kind == .sequence {
                        Image(systemName: "rectangle.stack").foregroundStyle(Studio.sky)
                    } else if let thumbnail {
                        Image(uiImage: thumbnail).resizable().scaledToFit()
                    } else {
                        Image(systemName: item.kind == .audio ? "waveform" : "photo.on.rectangle")
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if item.animation?.isAnimated == true {
                        Label("Animated", systemImage: "play.square.stack")
                            .font(.caption2.weight(.semibold))
                            .padding(3)
                            .background(.black.opacity(0.75))
                    } else if item.kind != .image && item.kind != .title {
                        Text(model.project.settings.frameRate.timecode(item.duration))
                            .font(.caption2.monospacedDigit())
                            .padding(3)
                            .background(.black.opacity(0.75))
                    }
                }
            Label(item.name, systemImage: item.isEmptySequence ? "arrow.up.right.square" : "plus.circle")
                .lineLimit(1)
                .truncationMode(.middle)
                .font(.caption)
        }
        .contentShape(Rectangle())
        .task(id: model.isOpen) {
            guard model.isOpen, item.kind != .audio, item.kind != .title, item.kind != .sequence, thumbnail == nil else { return }
            model.timelineThumbnail(for: item, at: .zero) { thumbnail = $0 }
        }
    }
}

extension MediaItem {
    var isEmptySequence: Bool { kind == .sequence && duration == .zero }
}
