import Combine
import EditorCore
import SwiftUI

struct MediaTile: View {
    @ObservedObject var model: EditorModel
    let item: MediaItem
    let compact: Bool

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
                } else {
                    ProjectPicture(model: model, item: item, time: .zero, placeholder: "photo.on.rectangle")
                        .foregroundStyle(Color.accentColor)
                }
            }
    }
}

/// Grid and bin rows can keep their view identity through relink, Undo
/// and subclip edits. Bind the picture to the actual requested sample.
struct ProjectPicture: View {
    let model: EditorModel
    let item: MediaItem
    let time: Time
    let placeholder: String
    var exact = false
    @State private var displayed: (ThumbnailCache.Frame, UIImage)?
    @State private var pending: AnyCancellable?

    var body: some View {
        let frame = model.isOpen ? model.thumbnails.frame(for: item, at: time, exact: exact) : nil
        Color.clear
            .overlay {
                if let displayed, displayed.0 == frame {
                    Image(uiImage: displayed.1).resizable().scaledToFit()
                } else {
                    Image(systemName: item.kind == .audio ? "waveform" : placeholder)
                }
            }
            .task(id: frame) {
                pending = nil
                displayed = nil
                guard let frame, !Task.isCancelled else { return }
                pending = model.visibleThumbnail(frame) { [picture = $displayed] image in
                    picture.wrappedValue = image.map { (frame, $0) }
                }
            }
            .onDisappear {
                pending = nil
                displayed = nil
            }
    }
}

extension MediaItem {
    var isEmptySequence: Bool { kind == .sequence && duration == .zero }
}
