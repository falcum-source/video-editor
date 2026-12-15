import Combine
import EditorCore
import UIKit

final class TimelineRenderStrip: UIView {
    private var segments: [RenderBarSegment] = []
    private var subscription: AnyCancellable?
    private var scale = TimelineScale(rate: .fps30, duration: .zero)
    private var left: CGFloat = 0

    func observe(_ model: EditorModel) {
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityIdentifier = "timeline.renderStatus"
        accessibilityLabel = "Preview at playhead"
        // The cache also publishes progress and storage changes. Only the bar moves these boundaries.
        subscription = model.renderCache.$bar.sink { [weak self] bar in
            self?.segments = bar
            self?.setNeedsDisplay()
        }
    }

    func update(_ scale: TimelineScale, left: CGFloat) {
        let changed = self.left != left || self.scale.pointsPerSecond != scale.pointsPerSecond
        self.scale = scale
        self.left = left
        if changed && !segments.isEmpty { setNeedsDisplay() }
    }

    // The engine merges adjacent runs and orders them by time. Skip everything left of the viewport.
    private func firstSegment(at x: CGFloat) -> Int {
        var low = 0, high = segments.count
        while low < high {
            let mid = low + (high - low) / 2
            if scale.x(segments[mid].range.end) <= x { low = mid + 1 } else { high = mid }
        }
        return low
    }

    override func draw(_ rect: CGRect) {
        guard !rect.isEmpty else { return }
        for segment in segments[firstSegment(at: left + rect.minX)...] {
            let start = scale.x(segment.range.start) - left
            if start >= rect.maxX { break }
            let end = min(rect.maxX, scale.x(segment.range.end) - left)
            let x = max(rect.minX, start)
            let height: CGFloat
            // Thickness gives a second cue when reds and greens are hard to distinguish.
            switch segment.status {
            case .none: continue
            case .unrendered:
                UIColor.systemRed.setFill()
                height = 2
            case .rendering:
                UIColor.systemYellow.setFill()
                height = 3
            case .rendered:
                UIColor.systemGreen.setFill()
                height = 4
            }
            UIRectFill(CGRect(x: x, y: bounds.maxY - height, width: end - x, height: height))
        }
    }

    override var accessibilityValue: String? {
        get {
            let time = scale.time(left + bounds.midX)
            let index = firstSegment(at: scale.x(time))
            guard index < segments.count else { return nil }
            switch segments[index].status {
            case .none: return "Live"
            case .unrendered: return "Needs rendering"
            case .rendering: return "Rendering"
            case .rendered: return "Rendered"
            }
        }
        set { super.accessibilityValue = newValue }
    }
}
