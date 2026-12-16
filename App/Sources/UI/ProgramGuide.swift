import Foundation

/// Coordinates are local to the fitted picture, before the Program border
/// and panel padding. They do not depend on preview quality or source pixels.
enum ProgramGuide: String, CaseIterable, Sendable {
    case action = "Action safe (90%)"
    case title = "Title safe (80%)"
    case thirds = "Rule of thirds"
    case centre = "Centre mark"

    func lines(in size: CGSize) -> [[CGPoint]] {
        let w = size.width, h = size.height
        guard w.isFinite, h.isFinite, w > 0, h > 0 else { return [] }
        switch self {
        case .action, .title:
            let inset: CGFloat = self == .action ? 0.05 : 0.1
            let x = w * inset, y = h * inset
            return [[CGPoint(x: x, y: y), CGPoint(x: w - x, y: y), CGPoint(x: w - x, y: h - y),
                     CGPoint(x: x, y: h - y), CGPoint(x: x, y: y)]]
        case .thirds:
            let x = w / 3, y = h / 3
            return [[CGPoint(x: x, y: 0), CGPoint(x: x, y: h)],
                    [CGPoint(x: w - x, y: 0), CGPoint(x: w - x, y: h)],
                    [CGPoint(x: 0, y: y), CGPoint(x: w, y: y)],
                    [CGPoint(x: 0, y: h - y), CGPoint(x: w, y: h - y)]]
        case .centre:
            let x = w / 2, y = h / 2, arm = min(12, min(w, h) * 0.08)
            return [[CGPoint(x: x - arm, y: y), CGPoint(x: x + arm, y: y)],
                    [CGPoint(x: x, y: y - arm), CGPoint(x: x, y: y + arm)]]
        }
    }
}
