import Combine
import SwiftUI

@MainActor
final class TimelineZoom: ObservableObject {
    enum Step {
        case narrower, fit, wider

        init?(actionID: String) {
            switch actionID {
            case "view.zoomIn": self = .wider
            case "view.zoomOut": self = .narrower
            case "view.zoomToFit": self = .fit
            default: return nil
            }
        }
    }
    weak var surface: TimelineSurface?
    var lastScale: CGFloat?
    private var pending: [Step] = []

    // A keyboard command can reveal Sequence before its surface exists.
    // Resolve Fit against the new viewport, never an outgoing tab's width.
    func request(_ step: Step) {
        if step == .fit { pending.removeAll(keepingCapacity: true) }
        pending.append(step)
        surface?.setNeedsLayout()
    }

    func takeRequests(for current: TimelineSurface) -> [Step] {
        guard current === surface, !pending.isEmpty else { return [] }
        defer { pending.removeAll() }
        return pending
    }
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
