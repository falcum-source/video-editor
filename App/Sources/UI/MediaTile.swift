import EditorCore
import SwiftUI

struct MediaTile: View {
    @ObservedObject var model: EditorModel
    let item: MediaItem
    let compact: Bool
    @State private var thumbnail: UIImage?

    var body: some View {
        Group {
            if compact {
                HStack(spacing: 5) {
                    poster.frame(width: 44)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).font(.caption.weight(.medium)).lineLimit(2)
                        info.foregroundStyle(Studio.muted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 44)
                .overlay(alignment: .bottom) { Divider().allowsHitTesting(false) }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    poster.overlay(alignment: .bottomTrailing) {
                        info.padding(3).background(.black.opacity(0.75))
                    }
                    name
                }
            }
        }
        .contentShape(Rectangle())
        .help(item.name)
        .task(id: model.isOpen) {
            guard model.isOpen, item.kind != .audio, item.kind != .title, item.kind != .sequence, thumbnail == nil else { return }
            model.timelineThumbnail(for: item, at: .zero) { thumbnail = $0 }
        }
    }

    private var name: some View {
        Label(item.name, systemImage: item.isEmptySequence ? "arrow.up.right.square" : "plus.circle")
            .lineLimit(1)
            .truncationMode(.middle)
            .font(.caption)
    }

    @ViewBuilder private var info: some View {
        if item.animation?.isAnimated == true {
            Label("Animated", systemImage: "play.square.stack")
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        } else if item.kind != .image && item.kind != .title {
            Text(model.project.settings.frameRate.timecode(item.duration))
                .font(.caption2.monospacedDigit())
                .minimumScaleFactor(0.8)
                .lineLimit(1)
        }
    }

    private var poster: some View {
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
    }
}

extension MediaItem {
    var isEmptySequence: Bool { kind == .sequence && duration == .zero }
}
