import Combine
import SwiftUI

@MainActor
final class TimelineZoom: ObservableObject {
    enum Step { case narrower, fit, wider }
    weak var surface: TimelineSurface?
    var lastScale: CGFloat?
}

struct TimelineZoomButtons: View {
    let zoom: TimelineZoom

    var body: some View {
        HStack(spacing: 0) {
            button("Zoom out timeline", "minus", .narrower)
            button("Fit sequence", "arrow.left.and.right.square", .fit)
            button("Zoom in timeline", "plus", .wider)
        }
        .buttonStyle(.plain)
        .font(.footnote.weight(.medium))
    }

    private func button(_ title: String, _ symbol: String, _ step: TimelineZoom.Step) -> some View {
        Button {
            zoom.surface?.changeZoom(step)
        } label: {
            ViewThatFits {
                if step == .fit { Text("Fit").fixedSize() }
                Image(systemName: symbol).font(.system(size: 16, weight: .medium))
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
    }
}
