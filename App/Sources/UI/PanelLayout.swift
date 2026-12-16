import Foundation

/// The preview uses the same rectangles as the workspace after a move. Hit testing
/// stays on the original rectangles so the target doesn't jump under a finger.
struct PanelLayout: Equatable {
    let size: CGSize
    let rowFraction: CGFloat
    let sideFraction: CGFloat
    let timelineFirst: Bool

    var floatTarget: CGRect {
        CGRect(x: (size.width - 156) / 2, y: size.height - 66, width: 156, height: 54)
    }

    // The only size condition that changes insertion menu choices. Divider
    // hit areas and previews still use the precise size at gesture start.
    var allowsMiddleRow: Bool { size.height >= 540 }

    // The editing strip must still fit a 44-point tool after pinning Export and its divider.
    static func pinsExport(available: CGFloat) -> Bool { available >= 89 }

    // Timecode, Marks and the padding need 136 points before playback controls.
    static func scrollsTransport(width: CGFloat) -> Bool { width < 136 + 3 * 44 }

    static func contentHeight(_ pane: EditorPane) -> CGFloat {
        switch pane {
        case .sequence: return 232 // Header, tools, ruler and two 44-point rows for fades and trims.
        case .program: return 136 // Header, transport and room for the picture.
        default: return 44
        }
    }

    private func minimumHeight(_ dock: PanelDock, in panels: PanelArrangement) -> CGFloat {
        (panels.groups[dock] ?? []).map { pane in
            Self.contentHeight(pane) + (panels.usesOriginalHeader(pane) ? 0 : 45)
        }.max() ?? 0
    }

    /// The upper and lower panes share one column edge. Drop guides and resize
    /// grips must span both even when their first panel ends halfway down the row.
    func columnFrame(_ top: PanelDock, in panels: PanelArrangement, frames: [PanelDock: CGRect]) -> CGRect? {
        guard let upper = frames[top] else { return nil }
        guard let lower = panels.column(top).dropFirst().first, let bottom = frames[lower] else { return upper }
        return upper.union(bottom)
    }

    // Compress gutters too during the zero-height part of a window resize.
    private func stackGap(_ total: CGFloat) -> CGFloat { min(3, max(0, total / 3)) }

    func stackHeight(_ top: PanelDock, in panels: PanelArrangement, total: CGFloat, percent: Int) -> CGFloat {
        let stack = panels.column(top)
        guard stack.count == 2 else { return total }
        let usable = max(0, total - stackGap(total))
        let upper = minimumHeight(top, in: panels)
        let lower = minimumHeight(stack[1], in: panels)
        // When the window shrinks, first protect the smaller set of controls.
        let minimum = min(upper, max(usable - lower, usable / 2))
        let maximum = max(minimum, usable - min(lower, max(usable - upper, usable / 2)))
        return min(maximum, max(minimum, usable * CGFloat(percent) / 100))
    }

    private func balancedRows(_ requested: [CGFloat], groups: [[PanelDock]],
                              in panels: PanelArrangement, available: CGFloat) -> [CGFloat] {
        // Reserve room for every tab so choosing a different one doesn't move the dividers.
        let minima: [CGFloat] = groups.map { row in
            row.map { dock in
                let stack = panels.column(dock)
                return stack.map { minimumHeight($0, in: panels) }.reduce(0, +) + (stack.count > 1 ? 3 : 0)
            }.max() ?? 0
        }
        if minima.reduce(0, +) > available {
            // Share the shortage per pane, not per column. At 330 pt a stacked
            // Project and Effects need 181 pt together. Sequence can scroll in the
            // remaining 146 pt. Cap each share at its minimum for a continuous resize.
            let stacked = groups[0].contains { panels.column($0).count == 2 }
            let gap = stacked ? stackGap(available) : 0
            var remaining = available - gap
            var result = minima
            if stacked {
                let half = (minima[0] - gap) / 2
                result[0] = half
                result.append(half)
            }
            let order = result.indices.sorted { result[$0] < result[$1] }
            for (offset, index) in order.enumerated() {
                let share = remaining / CGFloat(order.count - offset)
                result[index] = min(result[index], share)
                remaining -= result[index]
            }
            if stacked {
                let second = result.removeLast()
                result[0] += second + gap
            }
            return result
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
        // Four tabs next to Program need 220 points including the panel menu.
        // Use the whole group so a selection change never moves the divider.
        let sideMinimum: CGFloat = top.count == 2 && top.contains { $0 != .centre && panels.groups[$0]?.count == 4 }
            ? 220 : 208
        let wide = top.count == 4 && top.contains(.centre) && panels.hasTools
        let side: CGFloat
        if wide {
            // Reserve a usable monitor on a small iPad. As space increases
            // the two side stacks and inspector grow at a shared rate.
            let maximum = min(width / 4, max(132, (width - 286) / 3))
            side = min(maximum, max(208, width * sideFraction * 0.8))
        } else {
            side = standardWidth ?? min(max(sideMinimum, width * sideFraction), width / 3)
        }
        let count = [!top.isEmpty, middle, bottom].filter { $0 }.count
        let rowGap = min(3, size.height / CGFloat(max(1, 2 * count - 1)))
        let available = max(0, size.height - rowGap * CGFloat(max(0, count - 1)))
        var height: CGFloat
        if top.isEmpty { height = 0 }
        else if standardWidth != nil && count == 2 {
            height = PanelSplit.programHeight(size, fraction: rowFraction)
        }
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
            rects[.middle] = CGRect(x: 0, y: preceding > 0 ? preceding + rowGap : 0, width: size.width, height: centre)
        }
        var x: CGFloat = 0
        for dock in top {
            let w: CGFloat
            if (top.count > 3 && !wide) || !top.contains(.centre) { w = width / CGFloat(top.count) }
            else if dock == .centre { w = width - side * CGFloat(top.count - 1) }
            else { w = side }
            let y = timelineFirst ? size.height - height : 0
            let stack = panels.column(dock)
            if stack.count == 2 {
                let first = stackHeight(dock, in: panels, total: height, percent: panels.stackPercent(dock))
                let gap = stackGap(height)
                rects[dock] = CGRect(x: x, y: y, width: w, height: first)
                rects[stack[1]] = CGRect(x: x, y: y + min(height, first + gap),
                                         width: w, height: max(0, height - first - gap))
            } else {
                rects[dock] = CGRect(x: x, y: y, width: w, height: height)
            }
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

    /// Only these values change the guide around a dock. Keep the pointer
    /// position and the whole proposed workspace out of per-move comparisons.
    struct Highlight: Equatable {
        let label: String
        let frame: CGRect
        let divider: CGRect?
    }

    // A drag only changes the pointer position. Resolve all candidate layouts once,
    // with the same priority order for the preview and the final drop.
    struct DropMap {
        let bounds: CGRect
        let insertions: [Landing]
        fileprivate var regions: [(area: CGRect, drop: Landing?)] = []

        func highlight(at point: CGPoint) -> Highlight? {
            guard let plan = landing(at: point) else { return nil }
            return Highlight(label: plan.label, frame: plan.frame, divider: plan.divider)
        }

        func landing(at point: CGPoint) -> Landing? {
            guard bounds.contains(point) else { return nil }
            return regions.first { $0.area.contains(point) }?.drop
        }
    }

    func dropMap(_ pane: EditorPane, in initial: PanelArrangement, standardWidth: CGFloat?) -> DropMap {
        let bounds = CGRect(origin: .zero, size: size)
        guard let source = initial.dock(of: pane) else { return DropMap(bounds: bounds, insertions: []) }
        let rects = frames(initial, standardWidth: standardWidth)
        var map = DropMap(bounds: bounds, insertions: insertions(pane, in: initial, standardWidth: standardWidth))
        var floating = initial
        floating.float(pane)
        map.regions.append((floatTarget, Landing(label: "Float " + pane.rawValue,
                                                frame: floating.frame(for: pane, in: size), result: floating)))
        for window in initial.windows {
            map.regions.append((initial.frame(for: window, in: size), nil))
        }
        // Vertical divider targets span the whole column, including the
        // second tab strip in a stack. Give that strip the same full 44 pt
        // grouping area as the first, behind only Float and existing windows.
        let headerPriority = map.regions.count
        let columns = initial.columns
        let lower = Set(columns.flatMap { initial.column($0).dropFirst() })
        if lower.contains(source), let rect = rects[source] {
            let header = rect.divided(atDistance: 44, from: .minYEdge).slice
            map.regions.append((header, nil))
        }
        for candidate in map.insertions {
            guard let line = candidate.divider else { continue }
            if line.width == 4 {
                map.regions.append((line.insetBy(dx: -22, dy: 0), candidate))
            } else {
                // Reach into the preceding panel, leaving the full lower tab bar for grouping.
                let nextHeader = rects.values.map(\.minY).filter { $0 >= line.minY }.min()
                let end: CGFloat = line.minY == 0 ? 16 : (nextHeader ?? size.height)
                map.regions.append((CGRect(x: 0, y: end - 44, width: size.width, height: 44), candidate))
            }
        }
        for (dock, rect) in rects where dock != source {
            guard let other = initial.active(dock) else { continue }
            let (header, body) = rect.divided(atDistance: 44, from: .minYEdge)
            // Dropping near a single-panel column's original divider is a no-op.
            if columns.contains(dock), columns.contains(source), initial.column(source).count == 1,
               initial.groups[source] == [pane],
               let from = rects[source] {
                let left = (from.minX - 24).nextUp
                let neutral = CGRect(x: left, y: body.minY, width: from.maxX + 27 - left, height: body.height)
                map.regions.append((neutral.intersection(body), nil))
            }
            for (area, swap) in [(header, false), (body, true)] where !area.isEmpty {
                var next = initial
                next.move(pane, to: dock, swap: swap)
                guard let target = next.dock(of: pane), let frame = frames(next)[target] else { continue }
                let label = (swap ? "Swap with " : "Group with ") + other.rawValue
                let region = (area, Landing(label: label, frame: frame, result: next))
                if !swap && lower.contains(dock) { map.regions.insert(region, at: headerPriority) }
                else { map.regions.append(region) }
            }
        }
        return map
    }

    // The menu and the drag guides offer the same set of meaningful splits.
    func insertions(_ pane: EditorPane, in initial: PanelArrangement, standardWidth: CGFloat? = nil) -> [Landing] {
        let rects = frames(initial, standardWidth: standardWidth)
        let columns = initial.columns
        guard let first = columns.first, let row = columnFrame(first, in: initial, frames: rects) else { return [] }
        var plans: [Landing] = []
        let hasBottom = rects[.bottom] != nil
        let onlyMiddle = initial.groups[.middle] == [pane]
        if (!hasBottom && !onlyMiddle) || (hasBottom && rects[.middle] == nil && allowsMiddleRow) {
            let target: PanelDock = hasBottom ? .middle : .bottom
            var next = initial
            next.move(pane, to: target)
            if !next.columns.isEmpty, !hasBottom || next.active(.bottom) != nil, let frame = frames(next)[target] {
                // Centre the guide in the gutter. The next header owns its first pixel
                // for grouping, so a guide on row.minY would drop into the wrong panel.
                let gutter = timelineFirst ? row.minY - 1.5 : row.maxY + 1.5
                let edge = hasBottom ? gutter : (timelineFirst ? 0 : size.height)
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

extension PanelLayout {
    func sequenceFrame(sideBySide: Bool) -> CGRect {
        if sideBySide {
            let width = PanelSplit.phoneWidth(size, fraction: rowFraction)
            return CGRect(x: timelineFirst ? 0 : width + 3, y: 0,
                          width: max(0, size.width - width - 3), height: size.height)
        }
        let height = PanelSplit.programHeight(size, fraction: rowFraction)
        return CGRect(x: 0, y: timelineFirst ? 0 : height + 3,
                      width: size.width, height: max(0, size.height - height - 3))
    }

    /// Keep the custom workspace mounted while the recording controls cover Sequence.
    func recordingFrame(in panels: PanelArrangement) -> CGRect {
        if panels.windows.contains(.sequence) {
            return panels.frame(for: .sequence, in: size)
        }
        let rects = frames(panels)
        if let dock = panels.dock(of: .sequence), let frame = rects[dock], frame.width >= 300 {
            return frame
        }
        // A narrow sequence column cannot fit Record and Discard. Anchor a compact overlay
        // to the nearest edge of the workspace, below the permanent Home bar.
        let height = min(244, size.height)
        let width = min(430, size.width)
        let left = panels.dock(of: .sequence).flatMap { rects[$0] }?.midX ?? 0
        return CGRect(x: left < size.width / 2 ? 0 : size.width - width,
                      y: size.height - height, width: width, height: height)
    }
}

/// Owned by one workspace. Menu options depend on layout and placement, not
/// on the selected clip or player. Hold only the current workspace's plans.
/// Drag previews use their own drop map, including the divider geometry.
final class PanelMenuCache {
    struct Option {
        let label: String
        let result: PanelArrangement
    }

    final class Plans {
        let insertions: [Option]
        let stacks: [Option]

        fileprivate init(_ pane: EditorPane, layout: PanelLayout, panels: PanelArrangement) {
            insertions = layout.insertions(pane, in: panels).map { Option(label: $0.label, result: $0.result) }
            stacks = panels.columns.compactMap { top in
                var next = panels
                guard next.stack(pane, below: top) != nil, let upper = next.active(top) else { return nil }
                return Option(label: upper.rawValue, result: next)
            }
        }
    }

    private var allowsMiddleRow = false
    private var source: PanelArrangement?
    private var menus: [EditorPane: Plans] = [:]

    func plans(for pane: EditorPane, layout: PanelLayout, panels: PanelArrangement) -> Plans {
        // Plans store only labels and resulting docks, never pixel coordinates.
        // A Stage Manager resize can reuse them until an option appears or disappears.
        if allowsMiddleRow != layout.allowsMiddleRow || source != panels {
            menus.removeAll(keepingCapacity: true)
            allowsMiddleRow = layout.allowsMiddleRow
            source = panels
        }
        if let ready = menus[pane] { return ready }
        let fresh = Plans(pane, layout: layout, panels: panels)
        menus[pane] = fresh
        return fresh
    }

    /// The menu can still be open after a rearrangement. Check the live
    /// binding as well as identity in case SwiftUI hasn't redrawn it yet.
    func isCurrent(_ plans: Plans, for pane: EditorPane, panels: PanelArrangement) -> Bool {
        menus[pane] === plans && source == panels
    }
}
