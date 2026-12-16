import EditorCore
import Foundation

/// Coordinates are local to the displayed picture. Share the export
/// margins, with a tighter option for text near a television's edges.
enum ProgramGuide: String, CaseIterable, Sendable {
    case action = "Action safe (93%)"
    case title = "Title safe (90%)"
    case inset = "Extra title inset (80%)"
    case thirds = "Rule of thirds"
    case centre = "Centre mark"

    func lines(in size: CGSize) -> [[CGPoint]] {
        let w = size.width, h = size.height
        guard w.isFinite, h.isFinite, w > 0, h > 0 else { return [] }
        switch self {
        case .action, .title, .inset:
            let rect = switch self {
            case .action: SafeZones.actionSafeArea
            case .title: SafeZones.titleSafeArea
            default: NormalizedRect.inset(0.1)
            }
            let x = w * rect.x, y = h * rect.y
            let right = w * rect.maxX, bottom = h * rect.maxY
            return [[CGPoint(x: x, y: y), CGPoint(x: right, y: y), CGPoint(x: right, y: bottom),
                     CGPoint(x: x, y: bottom), CGPoint(x: x, y: y)]]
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

enum ProgramCoverage {
    static func rectangles(for platform: SocialPlatform?, pixels: CGSize, in size: CGSize) -> [CGRect] {
        guard let platform, pixels.height > pixels.width, pixels.width > 0, pixels.height < 1_000_000,
              size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return [] }
        let zones = SafeZones.zones(for: platform, width: Int(pixels.width), height: Int(pixels.height))
        return zones.covered.map {
            CGRect(x: $0.rect.x * size.width, y: $0.rect.y * size.height,
                   width: $0.rect.width * size.width, height: $0.rect.height * size.height)
        }
    }
}
