import EditorCore
import Foundation

/// The timeline has half a viewport of leading space and a fixed playhead.
/// Keep the requested frame identical between the guide and the actual drop.
struct TimelineDropTarget {
    let time: Time
    let x: CGFloat
    let row: Int?
    let band: CGRect

    init?(point: CGPoint, viewport: CGRect, offset: CGPoint, rowHeight: CGFloat,
          rows: Int, scale: TimelineScale) {
        guard point.x >= viewport.minX, point.x < viewport.maxX, point.y >= 0,
              point.y < viewport.maxY, rowHeight > 0 else { return nil }
        time = scale.time(offset.x + point.x - viewport.midX)
        x = viewport.midX + scale.x(time) - offset.x
        // Dropping on the ruler or in empty space lets the editor choose a track.
        let index = Int(floor((offset.y + point.y - viewport.minY) / rowHeight))
        if point.y >= viewport.minY, (0..<rows).contains(index) {
            row = index
            band = CGRect(x: viewport.minX, y: viewport.minY + CGFloat(index) * rowHeight - offset.y,
                          width: viewport.width, height: rowHeight).intersection(viewport)
        } else {
            row = nil
            band = .zero
        }
    }

    /// The visible part of the real clip, including a snapped start that
    /// may be outside the viewport on a long occupied track.
    init(landing: TimelineMediaDrop.Landing, duration: Time, row: Int, viewport: CGRect,
         offset: CGPoint, rowHeight: CGFloat, scale: TimelineScale) {
        time = landing.start
        x = viewport.midX + scale.x(time) - offset.x
        self.row = row
        let proposed = CGRect(x: x, y: viewport.minY + CGFloat(row) * rowHeight - offset.y + 2,
                              width: max(1, scale.x(duration)), height: max(1, rowHeight - 4))
        band = proposed.intersects(viewport) ? proposed.intersection(viewport) : .zero
    }
}
