import Combine
import EditorCore
import UIKit

final class TimelineRenderStrip: UIView {
    private let colors = RenderColors()
    private var drawn: TimelineTickWindow?
    private var subscription: AnyCancellable?
    private var scale = TimelineScale(rate: .fps30, duration: .zero)
    private var left: CGFloat = 0

    func observe(_ model: EditorModel) {
        isOpaque = false
        isUserInteractionEnabled = false
        clipsToBounds = true
        if colors.superview == nil {
            colors.isOpaque = false
            colors.isUserInteractionEnabled = false
            addSubview(colors)
        }
        isAccessibilityElement = true
        accessibilityIdentifier = "timeline.renderStatus"
        accessibilityLabel = "Preview at playhead"
        // The cache also publishes progress and storage changes. Only the bar moves these boundaries.
        subscription = model.renderCache.$bar.sink { [weak self] bar in
            guard let self else { return }
            colors.segments = bar
            colors.isHidden = !bar.contains { $0.status != .none }
            drawn = nil
            update(scale, left: left)
        }
    }

    func update(_ scale: TimelineScale, left: CGFloat) {
        self.scale = scale
        self.left = left
        guard !colors.isHidden, bounds.width > 0 else { return }
        if let drawn, drawn.covers(scale: scale, left: left, width: bounds.width) {
            colors.frame.origin.x = drawn.origin - left
            return
        }
        let next = TimelineTickWindow(scale: scale, left: left, width: bounds.width)
        drawn = next
        colors.frame = CGRect(x: next.origin - left, y: 0, width: next.width, height: 4)
        colors.left = next.origin
        colors.scale = scale
        colors.setNeedsDisplay()
    }

    override var accessibilityValue: String? {
        get {
            let time = scale.time(left + bounds.midX)
            let segments = colors.segments
            let index = colors.firstSegment(at: scale.x(time), scale: scale)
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

/// The cached drawing is wider than the viewport. Keep the accessibility
/// readout on the live playhead even when the drawing only moves.
private final class RenderColors: UIView {
    var segments: [RenderBarSegment] = []
    var scale = TimelineScale(rate: .fps30, duration: .zero)
    var left: CGFloat = 0

    // The engine merges adjacent runs and orders them by time. Skip everything left of the viewport.
    func firstSegment(at x: CGFloat, scale: TimelineScale) -> Int {
        var low = 0, high = segments.count
        while low < high {
            let mid = low + (high - low) / 2
            if scale.x(segments[mid].range.end) <= x { low = mid + 1 } else { high = mid }
        }
        return low
    }

    override func draw(_ rect: CGRect) {
        guard !rect.isEmpty else { return }
        for segment in segments[firstSegment(at: left + rect.minX, scale: scale)...] {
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
}
