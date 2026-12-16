import SwiftUI

struct ComparisonOverlay: View {
    let plate: ComparisonPlate
    let layout: ProgramComparisonLayout
    @GestureState private var drag: CGFloat = 0

    // Keep an interrupted swipe local. A resize or cancelled touch must
    // not leave the next drag anchored to an old x position.
    private func fraction(adding translation: CGFloat) -> CGFloat {
        layout.fraction(at: layout.divider(at: plate.comparison.share) + translation)
    }

    private var share: CGFloat { fraction(adding: drag) }
    private var leftTitle: String {
        plate.selection.source == .original ? "Original · no masks" : "Without colour"
    }

    var body: some View {
        let frame = layout.before
        let split = layout.mode == .split
        let edge = layout.divider(at: share)
        let width = split ? edge - frame.minX : frame.width
        ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)
            before
                .frame(width: plate.image == nil ? max(0, width) : frame.width, height: frame.height)
                .frame(width: max(0, width), alignment: .leading)
                .clipped()
                .allowsHitTesting(false)
                .offset(x: frame.minX, y: frame.minY)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Before, " + leftTitle)
                .accessibilityValue(plate.problem ?? (plate.image == nil ? "Loading" : "Ready"))
                .accessibilityIdentifier("program.before")
            tag(leftTitle, available: width)
                .offset(x: frame.minX, y: frame.minY)
            let right = split ? edge : layout.after.minX
            tag("Program", available: layout.after.maxX - right)
                .offset(x: right, y: layout.after.minY)
            if split {
                Rectangle().fill(Color.white).frame(width: 1, height: frame.height)
                    .shadow(color: .black, radius: 1)
                    .offset(x: edge - 0.5, y: frame.minY)
                    .allowsHitTesting(false)
                if layout.canDrag { divider }
            }
        }
    }

    @ViewBuilder private var before: some View {
        if let image = plate.image {
            Image(decorative: image, scale: 1).resizable().interpolation(.high)
        } else {
            Color.black.overlay {
                if let problem = plate.problem {
                    Text(problem).font(.caption).multilineTextAlignment(.center)
                        .foregroundStyle(Studio.muted).padding(5)
                } else {
                    ProgressView().tint(.white).controlSize(.small)
                }
            }
        }
    }

    @ViewBuilder private func tag(_ title: String, available: CGFloat) -> some View {
        if available > 57, layout.before.height > 50 {
            Text(title)
                .font(.caption2.weight(.medium)).lineLimit(1)
                .minimumScaleFactor(0.75)
                .foregroundStyle(Color.white)
                .padding(.horizontal, 5).padding(.vertical, 3)
                .background(Color.black.opacity(0.74))
                .frame(maxWidth: available - 8, alignment: .leading)
                .padding(4)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var divider: some View {
        let frame = layout.before
        let centre = layout.gripCentre(at: share)
        let line = layout.divider(at: share)
        return Color.clear
            .frame(width: 44, height: frame.height)
            .overlay {
                Image(systemName: "arrow.left.and.right")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 26, height: 22)
                    .foregroundStyle(Studio.sky)
                    .background(Studio.panel)
                    .overlay { Rectangle().strokeBorder(Studio.sky, lineWidth: 1) }
                    .offset(x: min(9, max(-9, line - centre)))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .updating($drag) { value, distance, _ in distance = value.translation.width }
                .onEnded { value in plate.comparison.share = fraction(adding: value.translation.width) })
            .onTapGesture(count: 2) { plate.comparison.share = 0.5 }
            .offset(x: centre - 22, y: frame.minY)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Comparison divider")
            .accessibilityValue("\(Int((share * 100).rounded())) percent before")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: plate.comparison.share = min(0.98, share + 0.05)
                case .decrement: plate.comparison.share = max(0.02, share - 0.05)
                @unknown default: break
                }
            }
            .accessibilityAction(named: "Centre divider") { plate.comparison.share = 0.5 }
    }
}
