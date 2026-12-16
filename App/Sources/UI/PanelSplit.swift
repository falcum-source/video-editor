import Foundation

/// A split is measured from the displayed edge, including the three-point gutter.
/// Layout hints use whole percentages, so neither the preview nor the drop drifts.
struct PanelSplit: Equatable {
    enum Direction { case rows, phoneColumns, left, right }

    let direction: Direction
    let layout: PanelLayout
    let panels: PanelArrangement?
    var paired = false

    var isSide: Bool { direction == .left || direction == .right }
    var limits: ClosedRange<Int> { isSide ? 36...48 : 40...60 }
    var value: Int { Int((isSide ? layout.sideFraction * 168 : layout.rowFraction * 100).rounded()) }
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
            guard let row = frames[first] else { return nil }
            if isSide {
                guard columns.count <= 3, let center = frames[.centre],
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
            let vertical = split.direction == .rows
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
