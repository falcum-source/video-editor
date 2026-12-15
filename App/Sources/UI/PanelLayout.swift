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

    static func contentHeight(_ pane: EditorPane) -> CGFloat {
        switch pane {
        case .sequence: return 216 // Header, tools, ruler and 72 points of tracks.
        case .program: return 136 // Header, transport and room for the picture.
        default: return 44
        }
    }

    private func balancedRows(_ requested: [CGFloat], groups: [[PanelDock]],
                              in panels: PanelArrangement, available: CGFloat) -> [CGFloat] {
        // Reserve room for every tab so choosing a different one doesn't move the dividers.
        let minima: [CGFloat] = groups.map { row in
            row.flatMap { panels.groups[$0] ?? [] }.map { pane in
                Self.contentHeight(pane) + (panels.usesOriginalHeader(pane) ? 0 : 45)
            }.max() ?? 0
        }
        let count = minima.filter { $0 > 0 }.count
        if minima.reduce(0, +) > available {
            // In a short multitasking window each panel can scroll to expose its controls.
            return minima.map { $0 == 0 ? 0 : available / CGFloat(count) }
        }
        let surplus = zip(requested, minima).map { max(0, $0 - $1) }
        let extra = surplus.reduce(0, +)
        let deficit = zip(requested, minima).map { max(0, $1 - $0) }.reduce(0, +)
        guard deficit > 0, extra > 0 else { return requested }
        return zip(minima, surplus).map { $0 + $1 * max(0, 1 - deficit / extra) }
    }

    func frames(_ panels: PanelArrangement, standardWidth: CGFloat? = nil) -> [PanelDock: CGRect] {
        let top = panels.columns
        let middle = panels.active(.middle) != nil
        let bottom = panels.active(.bottom) != nil
        let width = size.width - 3 * CGFloat(max(0, top.count - 1))
        let side = standardWidth ?? min(max(208, width * sideFraction), width / 3)
        let count = [!top.isEmpty, middle, bottom].filter { $0 }.count
        let available = max(0, size.height - 3 * CGFloat(max(0, count - 1)))
        var height: CGFloat
        if top.isEmpty { height = 0 }
        else if count == 3 { height = available * rowFraction * 0.8 }
        else if count == 2 { height = min(available, size.height * rowFraction) }
        else { height = available }
        var centre = !middle ? 0 : (count == 3 ? available * 0.25 : (bottom ? available / 2 : available - height))
        var lower = available - height - centre
        if count > 1, standardWidth == nil {
            let rows = balancedRows([height, centre, lower], groups: [top, [.middle], [.bottom]],
                                    in: panels, available: available)
            (height, centre, lower) = (rows[0], rows[1], rows[2])
        }
        var rects: [PanelDock: CGRect] = [:]
        if bottom {
            rects[.bottom] = CGRect(x: 0, y: timelineFirst ? 0 : size.height - lower, width: size.width, height: lower)
        }
        if middle {
            let preceding = timelineFirst ? lower : height
            rects[.middle] = CGRect(x: 0, y: preceding > 0 ? preceding + 3 : 0, width: size.width, height: centre)
        }
        var x: CGFloat = 0
        for dock in top {
            let w: CGFloat
            if top.count > 3 || !top.contains(.centre) { w = width / CGFloat(top.count) }
            else if dock == .centre { w = width - side * CGFloat(top.count - 1) }
            else { w = side }
            rects[dock] = CGRect(x: x, y: timelineFirst ? size.height - height : 0, width: w, height: height)
            x += w + 3
        }
        return rects
    }

    struct Landing {
        let label: String
        let frame: CGRect
        let result: PanelArrangement
        var divider: CGRect?
    }

    func landing(_ pane: EditorPane, at point: CGPoint, in initial: PanelArrangement,
                 standardWidth: CGFloat?) -> Landing? {
        guard CGRect(origin: .zero, size: size).contains(point), initial.dock(of: pane) != nil else { return nil }
        var next = initial
        if floatTarget.contains(point) {
            next.float(pane)
            return Landing(label: "Float " + pane.rawValue, frame: next.frame(for: pane, in: size), result: next)
        }
        guard !initial.windows.contains(where: { initial.frame(for: $0, in: size).contains(point) }) else { return nil }
        let rects = frames(initial, standardWidth: standardWidth)
        for candidate in insertions(pane, in: initial, standardWidth: standardWidth) {
            guard let line = candidate.divider else { continue }
            let vertical = line.width == 4
            if vertical {
                if line.insetBy(dx: -22, dy: 0).contains(point) { return candidate }
            } else {
                // Reach into the preceding panel, leaving the full lower tab bar for grouping.
                let nextHeader = rects.values.map(\.minY).filter { $0 >= line.minY }.min()
                let end: CGFloat = line.minY == 0 ? 16 : (nextHeader ?? size.height)
                if point.y >= end - 44 && point.y < end { return candidate }
            }
        }
        for (dock, rect) in rects where rect.contains(point) {
            guard initial.dock(of: pane) != dock, let other = initial.active(dock) else { return nil }
            let swap = point.y >= rect.minY + 44
            // A divider right beside a single-panel column would insert it back
            // in the same place. Keep that drop neutral on both sides of the gap.
            if swap, initial.columns.contains(dock), let source = initial.dock(of: pane),
               initial.columns.contains(source), initial.groups[source] == [pane], let from = rects[source],
               point.x > from.minX - 24, point.x < from.maxX + 27 { return nil }
            next.move(pane, to: dock, swap: swap)
            guard let frame = frames(next)[dock] else { return nil }
            return Landing(label: (swap ? "Swap with " : "Group with ") + other.rawValue,
                           frame: frame, result: next)
        }
        return nil
    }

    // The menu and the drag guides offer the same set of meaningful splits.
    func insertions(_ pane: EditorPane, in initial: PanelArrangement, standardWidth: CGFloat? = nil) -> [Landing] {
        let rects = frames(initial, standardWidth: standardWidth)
        let columns = initial.columns
        guard let first = columns.first, let row = rects[first] else { return [] }
        var plans: [Landing] = []
        let hasBottom = rects[.bottom] != nil
        let onlyMiddle = initial.groups[.middle] == [pane]
        if (!hasBottom && !onlyMiddle) || (hasBottom && rects[.middle] == nil && size.height >= 540) {
            let target: PanelDock = hasBottom ? .middle : .bottom
            var next = initial
            next.move(pane, to: target)
            if !next.columns.isEmpty, !hasBottom || next.active(.bottom) != nil, let frame = frames(next)[target] {
                let edge = hasBottom ? (timelineFirst ? row.minY : row.maxY) : (timelineFirst ? 0 : size.height)
                let line = CGRect(x: 0, y: max(0, min(size.height - 4, edge - 2)), width: size.width, height: 4)
                plans.append(Landing(label: hasBottom ? "Insert middle row" : "Insert row", frame: frame,
                                     result: next, divider: line))
            }
        }
        let edges = columns.compactMap { rects[$0]?.minX } + [size.width]
        for (index, edge) in edges.enumerated() {
            var next = initial
            guard let target = next.insertColumn(pane, at: index), let frame = frames(next)[target] else { continue }
            let names = next.columns.compactMap { next.active($0)?.rawValue }
            let label: String
            if index == 0 { label = "Insert on the left" }
            else if index == columns.count { label = "Insert on the right" }
            else if let i = next.columns.firstIndex(of: target), i > 0, i + 1 < names.count {
                label = "Insert between " + names[i - 1] + " and " + names[i + 1]
            } else { label = "Insert column" }
            let line = CGRect(x: max(0, min(size.width - 4, edge - 2)), y: row.minY + 44,
                              width: 4, height: max(0, row.height - 44))
            plans.append(Landing(label: label, frame: frame, result: next, divider: line))
        }
        return plans
    }
}
