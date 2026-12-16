import Foundation

/// A split is measured from the displayed edge, including the three-point gutter.
/// Layout hints use whole percentages, so neither the preview nor the drop drifts.
struct PanelSplit: Equatable {
    enum Direction: Equatable { case rows, phoneColumns, left, right, stack(PanelDock) }

    let direction: Direction
    let layout: PanelLayout
    let panels: PanelArrangement?
    var paired = false

    var isSide: Bool { direction == .left || direction == .right }
    var stack: PanelDock? {
        if case .stack(let top) = direction { return top }
        return nil
    }
    var vertical: Bool { direction == .rows || stack != nil }
    var limits: ClosedRange<Int> {
        if stack != nil { return 30...70 }
        return isSide ? 36...48 : 40...60
    }
    var value: Int {
        if let stack, let panels { return panels.stackPercent(stack) }
        return Int((isSide ? layout.sideFraction * 168 : layout.rowFraction * 100).rounded())
    }
    private var reversed: Bool { isSide ? direction == .right : layout.timelineFirst }

    // Keep a usable Program row and a full timeline track wherever both fit.
    // In still shorter windows the Sequence panel scrolls at its minimum height.
    static func programHeight(_ size: CGSize, fraction: CGFloat) -> CGFloat {
        let available = max(0, size.height - 3)
        let minimum = min(available / 2, PanelLayout.contentHeight(.program))
        let maximum = max(minimum, available - PanelLayout.contentHeight(.sequence))
        return min(maximum, max(minimum, size.height * fraction))
    }

    static func phoneWidth(_ size: CGSize, fraction: CGFloat) -> CGFloat {
        min(max(280, size.width * fraction), max(280, size.width - 289))
    }

    static func sideWidth(_ size: CGSize, fraction: CGFloat) -> CGFloat {
        min(max(208, size.width * fraction), (size.width - 286) / 2)
    }

    /// nil when the split no longer exists, for example when the last side panel floats.
    func grip(_ percent: Int) -> CGPoint? {
        let size = layout.size
        let ratio = CGFloat(percent) / 100
        if let stack {
            guard let panels, panels.column(stack).count == 2,
                  let rect = layout.columnFrame(stack, in: panels, frames: layout.frames(panels)) else { return nil }
            let height = layout.stackHeight(stack, in: panels, total: rect.height, percent: percent)
            return CGPoint(x: rect.midX, y: rect.minY + height + 1.5)
        }
        if direction == .phoneColumns {
            let width = Self.phoneWidth(size, fraction: ratio)
            return CGPoint(x: reversed ? size.width - width - 1.5 : width + 1.5, y: size.height / 2)
        }
        if let panels {
            let columns = panels.columns
            guard let first = columns.first else { return nil }
            let candidate = PanelLayout(size: size, rowFraction: isSide ? layout.rowFraction : ratio,
                                        sideFraction: isSide ? CGFloat(percent) / 168 : layout.sideFraction,
                                        timelineFirst: layout.timelineFirst)
            let frames = candidate.frames(panels)
            guard let row = candidate.columnFrame(first, in: panels, frames: frames) else { return nil }
            if isSide {
                guard columns.count <= 3 || (columns.count == 4 && panels.hasTools),
                      columns.contains(.centre),
                      let center = candidate.columnFrame(.centre, in: panels, frames: frames),
                      reversed ? columns.last != .centre : first != .centre else { return nil }
                return CGPoint(x: reversed ? center.maxX + 1.5 : center.minX - 1.5, y: center.midY)
            }
            guard frames[.bottom] != nil || frames[.middle] != nil else { return nil }
            return CGPoint(x: size.width / 2, y: reversed ? row.minY - 1.5 : row.maxY + 1.5)
        }
        if isSide {
            let width = paired ? Self.sideWidth(size, fraction: CGFloat(percent) / 168) : size.width * ratio
            let row = Self.programHeight(size, fraction: layout.rowFraction)
            return CGPoint(x: reversed ? size.width - width - 1.5 : width + 1.5,
                           y: layout.timelineFirst ? size.height - row / 2 : row / 2)
        }
        let height = Self.programHeight(size, fraction: ratio)
        return CGPoint(x: size.width / 2, y: reversed ? size.height - height - 1.5 : height + 1.5)
    }

    var origin: CGPoint? {
        guard let low = grip(limits.lowerBound), let high = grip(limits.upperBound),
              abs(high.x - low.x) + abs(high.y - low.y) >= 1 else { return nil }
        return grip(value)
    }

    /// Compute feasible sizes once at gesture start. A short window can clamp several
    /// adjacent percentages to the same edge, so select by actual distance.
    struct Drag {
        let split: PanelSplit
        let origin: CGPoint
        private let stops: [(percent: Int, point: CGPoint)]

        init(_ split: PanelSplit, from origin: CGPoint) {
            self.split = split
            self.origin = origin
            self.stops = split.limits.compactMap { percent in
                split.grip(percent).map { (percent, $0) }
            }
        }

        func destination(_ delta: CGSize) -> (percent: Int, point: CGPoint) {
            let vertical = split.vertical
            let distance = vertical ? delta.height : delta.width
            var best = (percent: split.value, point: origin)
            var error = abs(distance)
            for stop in stops {
                let offset = vertical ? stop.point.y - origin.y : stop.point.x - origin.x
                let difference = abs(offset - distance)
                if difference < error || (difference == error &&
                    abs(stop.percent - split.value) < abs(best.percent - split.value)) {
                    best = stop
                    error = difference
                }
            }
            return best
        }
    }
}
