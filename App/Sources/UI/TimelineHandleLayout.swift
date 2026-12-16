import Foundation

/// Keep the full 44-point targets inside the scrolling picture, clear of the
/// track header and ruler. The yellow trim marks still follow the actual cut.
struct TimelineHandleLayout {
    let viewport: CGRect
    let trimTop: CGFloat
    let fadeTop: CGFloat?

    init?(viewport: CGRect, rowCenter: CGFloat, fades: Bool) {
        guard viewport.width >= 44, viewport.height >= 44,
              rowCenter >= viewport.minY, rowCenter <= viewport.maxY else { return nil }
        self.viewport = viewport
        if fades && viewport.height >= 88 {
            trimTop = min(max(rowCenter, viewport.minY + 44), viewport.maxY - 44)
            fadeTop = trimTop - 44
        } else {
            // Edge-only tools and transient sizes during a resize need just one row.
            trimTop = min(max(rowCenter - 22, viewport.minY), viewport.maxY - 44)
            fadeTop = nil
        }
    }

    // At 72 points/sec even a half-second clip can disappear under the
    // handles. Preserve the middle for a hold-to-move or a second tap.
    func bodyCenter(left: CGFloat, right: CGFloat) -> CGFloat? {
        guard right - left < 88, left >= viewport.minX, right <= viewport.maxX else { return nil }
        let center = (left + right) / 2
        guard center > viewport.minX + 44, center < viewport.maxX - 44 else { return nil }
        return center
    }

    func centers(_ left: CGFloat, _ right: CGFloat, clearing body: CGFloat? = nil) -> (left: CGFloat?, right: CGFloat?) {
        let visible = viewport.minX...viewport.maxX
        let low = viewport.minX + 22, high = viewport.maxX - 22
        if visible.contains(left), visible.contains(right) {
            if viewport.width < 88 {
                return abs(left - viewport.midX) <= abs(right - viewport.midX)
                    ? (viewport.midX, nil) : (nil, viewport.midX)
            }
            if let body {
                // Keep both 44-point controls inside the viewport, narrowing
                // the middle lane first when the clip approaches an edge.
                let offset = min(44, body - low, high - body)
                return (max(low, min(left, body - offset)), min(high, max(right, body + offset)))
            }
            // Split the available space symmetrically for short clips or touching fades.
            let split = min(max((left + right) / 2, low + 22), high - 22)
            return (max(low, min(left, split - 22)), min(high, max(right, split + 22)))
        }
        return (visible.contains(left) ? min(max(left, low), high) : nil,
                visible.contains(right) ? min(max(right, low), high) : nil)
    }
}
