import SwiftUI

/// The player updates its own layer. Only resizing the picture or changing
/// the chosen guides needs new artwork.
struct ProgramGuideOverlay: View, Equatable {
    let guides: Set<ProgramGuide>

    var body: some View {
        Canvas { context, size in
            for guide in ProgramGuide.allCases where guides.contains(guide) {
                var path = Path()
                for points in guide.lines(in: size) {
                    guard let first = points.first else { continue }
                    path.move(to: first)
                    for point in points.dropFirst() { path.addLine(to: point) }
                }
                let dash: [CGFloat] = guide == .title ? [5, 3] : []
                let ink: Color = guide == .title || guide == .centre ? Studio.sky : .white
                context.stroke(path, with: .color(.black.opacity(0.5)), style: StrokeStyle(lineWidth: 2, dash: dash))
                context.stroke(path, with: .color(ink.opacity(guide == .thirds ? 0.64 : 0.9)),
                               style: StrokeStyle(lineWidth: 1, dash: dash))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
