import EditorCore
import SwiftUI

/// The player updates its own layer. Only resizing the picture or changing
/// the chosen guides needs new artwork.
struct ProgramGuideOverlay: View, Equatable {
    let guides: Set<ProgramGuide>
    let picture: CGRect
    let pixels: CGSize
    let platform: SocialPlatform?

    var body: some View {
        Canvas { context, _ in
            guard !picture.isEmpty else { return }
            // Draw in the visible panel, never in an 8x-sized canvas.
            let size = picture.size
            context.translateBy(x: picture.minX, y: picture.minY)
            let areas = ProgramCoverage.rectangles(for: platform, pixels: pixels, in: size)
            if !areas.isEmpty {
                var covered = Path()
                for area in areas { covered.addRect(area) }
                context.fill(covered, with: .color(.orange.opacity(0.28)))
                context.stroke(covered, with: .color(.orange.opacity(0.7)), lineWidth: 1)
            }
            for guide in ProgramGuide.allCases where guides.contains(guide) {
                var path = Path()
                for points in guide.lines(in: size) {
                    guard let first = points.first else { continue }
                    path.move(to: first)
                    for point in points.dropFirst() { path.addLine(to: point) }
                }
                let dash: [CGFloat] = guide == .inset ? [2, 2] : guide == .title ? [5, 3] : []
                let ink: Color = guide == .title || guide == .centre || guide == .inset ? Studio.sky : .white
                context.stroke(path, with: .color(.black.opacity(0.5)), style: StrokeStyle(lineWidth: 2, dash: dash))
                context.stroke(path, with: .color(ink.opacity(guide == .thirds ? 0.64 : 0.9)),
                               style: StrokeStyle(lineWidth: 1, dash: dash))
            }
            context.stroke(Path(CGRect(origin: .zero, size: size)), with: .color(.white.opacity(0.32)), lineWidth: 1)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
