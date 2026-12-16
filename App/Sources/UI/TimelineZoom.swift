import Combine
import EditorCore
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
    let mediaSession = UUID()
    weak var projectDrag: ProjectItemTransfer.Drag?
    let trimSelection = TimelineToolSelection()
    weak var surface: TimelineSurface?
    var lastScale: CGFloat?
    private var pending: [Step] = []
    private weak var owner: EditorModel?
    private var path: [UUID]?
    var hasRequests: Bool { !pending.isEmpty }

    // A keyboard command can reveal Sequence before its surface exists.
    // Resolve Fit against the new viewport, never an outgoing tab's width.
    func request(_ step: Step, in model: EditorModel? = nil) {
        if step == .fit || owner !== model || path != model?.timelinePath {
            pending.removeAll(keepingCapacity: true)
        }
        owner = model
        path = model?.timelinePath
        pending.append(step)
        surface?.setNeedsLayout()
    }

    func takeRequests(for current: TimelineSurface, in model: EditorModel? = nil, ready: Bool = true) -> [Step] {
        guard current === surface, !pending.isEmpty else { return [] }
        // A decelerating timeline is temporarily busy. A different sequence
        // or closed project must never inherit a previous timeline's shortcuts.
        guard owner === model, path == model?.timelinePath, model?.retired != true,
              model?.project.duration != .zero else {
            pending.removeAll()
            return []
        }
        guard ready else { return [] }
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
