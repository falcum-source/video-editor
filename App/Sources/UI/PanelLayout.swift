import Foundation

/// The preview uses the same rectangles as the workspace after a move. Hit testing
/// stays on the original rectangles so the target doesn't jump under a finger.
struct PanelLayout {
    let size: CGSize
    let rowFraction: CGFloat
    let sideFraction: CGFloat
    let timelineFirst: Bool

    var floatTarget: CGRect {
        CGRect(x: (size.width - 156) / 2, y: size.height - 66, width: 156, height: 54)
    }

    func frames(_ panels: PanelArrangement, standardWidth: CGFloat? = nil) -> [PanelDock: CGRect] {
        let top = PanelDock.allCases.filter { $0 != .bottom && panels.active($0) != nil }
        let bottom = panels.active(.bottom) != nil
        let width = size.width - 3 * CGFloat(max(0, top.count - 1))
        let side = standardWidth ?? min(max(208, width * sideFraction), width / 3)
        let height = top.isEmpty ? 0 : (bottom ? size.height * rowFraction : size.height)
        let gap: CGFloat = bottom && !top.isEmpty ? 3 : 0
        let lower = max(0, size.height - height - gap)
        var rects: [PanelDock: CGRect] = [:]
        if bottom {
            rects[.bottom] = CGRect(x: 0, y: timelineFirst ? 0 : height + gap, width: size.width, height: lower)
        }
        var x: CGFloat = 0
        for dock in top {
            let w: CGFloat
            if !top.contains(.centre) { w = width / CGFloat(top.count) }
            else if dock == .centre { w = width - side * CGFloat(top.count - 1) }
            else { w = side }
            rects[dock] = CGRect(x: x, y: timelineFirst ? lower + gap : 0, width: w, height: height)
            x += w + 3
        }
        return rects
    }

    struct Landing {
        let label: String
        let frame: CGRect
        let result: PanelArrangement
    }

    func landing(_ pane: EditorPane, at point: CGPoint, in initial: PanelArrangement,
                 standardWidth: CGFloat?) -> Landing? {
        var next = initial
        if floatTarget.contains(point) {
            next.float(pane)
            return Landing(label: "Float " + pane.rawValue, frame: next.frame(for: pane, in: size), result: next)
        }
        guard !initial.windows.contains(where: { initial.frame(for: $0, in: size).contains(point) }) else { return nil }
        for (dock, rect) in frames(initial, standardWidth: standardWidth) where rect.contains(point) {
            guard initial.dock(of: pane) != dock, let other = initial.active(dock) else { return nil }
            let swap = point.y >= rect.minY + 44
            next.move(pane, to: dock, swap: swap)
            guard let frame = frames(next)[dock] else { return nil }
            return Landing(label: (swap ? "Swap with " : "Group with ") + other.rawValue,
                           frame: frame, result: next)
        }
        return nil
    }
}
