import SwiftUI

struct PanelDividers: View {
    let layout: PanelLayout
    var panels: PanelArrangement?
    var phoneColumns = false
    var left = true
    var right = true
    @Binding var monitorPercent: Int
    @Binding var browserPercent: Int

    var body: some View {
        ZStack {
            PanelResizeGrip(split: PanelSplit(direction: phoneColumns ? .phoneColumns : .rows,
                                              layout: layout, panels: panels), percent: $monitorPercent)
            if left {
                PanelResizeGrip(split: PanelSplit(direction: .left, layout: layout, panels: panels, paired: right),
                                percent: $browserPercent)
            }
            if right {
                PanelResizeGrip(split: PanelSplit(direction: .right, layout: layout, panels: panels, paired: left),
                                percent: $browserPercent)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height)
    }
}

/// Only this overlay follows a pointer. Save the new size and reflow the editor once, on release.
struct PanelResizeGrip: View {
    let split: PanelSplit
    @Binding var percent: Int
    var columnWidth: CGFloat? = nil
    @State private var drag: PanelSplit.Drag?
    @GestureState private var translation: CGSize? = nil

    var body: some View {
        if let point = (drag?.split == split ? drag?.origin : split.origin) {
            handle(at: point)
        }
    }

    private func handle(at point: CGPoint) -> some View {
        let vertical = split.vertical
        let resizing = drag?.split == split
        let target = resizing ? drag?.destination(translation ?? .zero).point ?? point : point
        return Capsule()
            .fill(resizing ? Studio.sky : Studio.muted)
            .frame(width: vertical ? 32 : 5, height: vertical ? 5 : 32)
            .padding(3)
            .background(Studio.canvas, in: Capsule())
            .frame(width: vertical ? 44 : 22, height: vertical ? 22 : 44)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .global)
                .updating($translation) { value, state, transaction in
                    transaction.disablesAnimations = true
                    state = value.translation
                }
                .onChanged { _ in
                    if drag == nil { drag = PanelSplit.Drag(split, from: point) }
                }
                .onEnded { value in
                    defer { drag = nil }
                    guard let drag, drag.split == split, percent == split.value else { return }
                    percent = drag.destination(value.translation).percent
                })
            .onChange(of: translation == nil) { _, ended in if ended { drag = nil } }
            .onDisappear { drag = nil }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(split.stack != nil ? "Resize stacked panels" : (split.isSide ? "Resize side panels" : "Resize preview"))
            .accessibilityValue(split.isSide ? "Size \(percent)" : "\(percent) percent")
            .accessibilityAdjustableAction { direction in
                let step = direction == .increment ? 1 : -1
                var candidate = percent + step
                while split.limits.contains(candidate) {
                    if split.grip(candidate) != point { percent = candidate; break }
                    candidate += step
                }
            }
            .overlay {
                if resizing {
                    Rectangle().fill(Studio.sky)
                        .frame(width: vertical ? (columnWidth ?? split.layout.size.width) : 2,
                               height: vertical ? 2 : split.layout.size.height)
                        .offset(y: vertical ? 0 : split.layout.size.height / 2 - point.y)
                        .allowsHitTesting(false)
                }
            }
            .position(target)
    }
}
