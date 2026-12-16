import Foundation

/// Viewport coordinates throughout a direct clip edit. Keep subpixel progress
/// here, but compensate the drag using the offset UIKit actually displayed.
struct TimelineEdgeScroll {
    let viewport: CGRect
    let start: CGPoint
    private let grab: CGPoint
    private let maximum: CGPoint
    private let allowsRows: Bool
    private(set) var offset: CGPoint
    private(set) var finger: CGPoint

    init(viewport: CGRect, content: CGSize, offset: CGPoint, grab: CGPoint, allowsRows: Bool) {
        self.viewport = viewport
        self.grab = grab
        self.start = offset
        self.offset = offset
        self.finger = grab
        self.allowsRows = allowsRows
        maximum = CGPoint(x: max(0, content.width - viewport.width), y: max(0, content.height - viewport.height))
    }

    func dragX(at x: CGFloat, displayed: CGPoint) -> CGFloat {
        x + (displayed.x - start.x)
    }

    mutating func aim(at point: CGPoint) {
        finger = point
    }

    var moving: Bool { speed != .zero }

    private var speed: CGPoint {
        guard viewport.contains(finger) else { return .zero }
        let x = velocity(finger.x - viewport.minX, length: viewport.width, movement: finger.x - grab.x,
                         offset: offset.x, initial: start.x, limit: maximum.x, vertical: false)
        let y = allowsRows ? velocity(finger.y - viewport.minY, length: viewport.height, movement: finger.y - grab.y,
                                      offset: offset.y, initial: start.y, limit: maximum.y, vertical: true) : 0
        return CGPoint(x: x, y: y)
    }

    private func velocity(_ point: CGFloat, length: CGFloat, movement: CGFloat, offset: CGFloat,
                          initial: CGFloat, limit: CGFloat, vertical: Bool) -> CGFloat {
        let edge = min(vertical ? 30 : 48, length * 0.2)
        let distance = min(point, length - point)
        let direction: CGFloat = point < length / 2 ? -1 : 1
        // A hold near a cut, a vertical lane change or jitter must not start
        // a horizontal pan. A trim handle may start inside the edge band.
        // Returning to that edge after scrolling away must also allow reversal.
        let returning = (offset - initial) * direction < 0
        guard edge > 0, distance < edge, returning || movement * direction >= (vertical ? 14 : 6),
              direction < 0 ? offset > 0 : offset < limit else { return 0 }
        let depth = 1 - distance / edge
        let peak = min(vertical ? 200 : 460, length * 1.2)
        return direction * max(12, peak * depth * depth)
    }

    /// Limit a delayed display callback so a dropped frame never causes a jump.
    mutating func advance(seconds: TimeInterval) {
        let step = CGFloat(min(1.0 / 30, max(0, seconds)))
        let velocity = speed
        offset.x = min(maximum.x, max(0, offset.x + step * velocity.x))
        offset.y = min(maximum.y, max(0, offset.y + step * velocity.y))
    }
}
