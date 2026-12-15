import SwiftUI

// Only the overlay observes pointer updates. The player, timeline and saved layout
// stay untouched until a valid drop.
private final class PanelPointer: ObservableObject {
    @Published var drag: (pane: EditorPane, point: CGPoint)?
}

private struct PanelDragContext {
    let pointer: PanelPointer
    let layout: PanelLayout
    let initial: PanelArrangement
    let standardWidth: CGFloat?
    let commit: (PanelArrangement) -> Void

    func landing(_ pane: EditorPane, at point: CGPoint) -> PanelLayout.Landing? {
        layout.landing(pane, at: point, in: initial, standardWidth: standardWidth)
    }
}

private struct PanelDragKey: EnvironmentKey {
    static let defaultValue: PanelDragContext? = nil
}

private extension EnvironmentValues {
    var panelDrag: PanelDragContext? {
        get { self[PanelDragKey.self] }
        set { self[PanelDragKey.self] = newValue }
    }
}

struct PanelDragSurface: ViewModifier {
    let enabled: Bool
    let layout: PanelLayout
    let initial: PanelArrangement
    let standardWidth: CGFloat?
    let commit: (PanelArrangement) -> Void
    @State private var pointer = PanelPointer()

    func body(content: Content) -> some View {
        let context = PanelDragContext(pointer: pointer, layout: layout, initial: initial,
                                       standardWidth: standardWidth, commit: commit)
        content
            .environment(\.panelDrag, enabled ? context : nil)
            .overlay {
                if enabled {
                    PanelGuide(pointer: pointer, context: context)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .coordinateSpace(name: "panelWorkspace")
            .onChange(of: layout.size) { _, _ in pointer.drag = nil }
            .onChange(of: enabled) { _, _ in pointer.drag = nil }
    }
}

struct PanelTabDrag: ViewModifier {
    let pane: EditorPane?
    var fallback: String? = nil
    @Environment(\.panelDrag) private var context
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var moving = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if let pane, let context, context.initial.dock(of: pane) != nil {
            content
                .simultaneousGesture(DragGesture(minimumDistance: 8, coordinateSpace: .named("panelWorkspace"))
                    .updating($moving) { _, active, _ in active = true }
                    .onChanged { value in
                        let pointer = context.pointer
                        guard pointer.drag == nil || pointer.drag?.pane == pane else { return }
                        pointer.drag = (pane, value.location)
                    }
                    .onEnded { value in
                        guard context.pointer.drag?.pane == pane else { return }
                        context.pointer.drag = nil
                        if let drop = context.landing(pane, at: value.location) {
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                                context.commit(drop.result)
                            }
                        }
                    })
                .onChange(of: moving) { _, active in
                    if !active && context.pointer.drag?.pane == pane { context.pointer.drag = nil }
                }
        } else if context == nil, let fallback {
            content.draggable(fallback)
        } else {
            content
        }
    }
}

private struct PanelGuide: View {
    @ObservedObject var pointer: PanelPointer
    let context: PanelDragContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let drag = pointer.drag {
            let layout = context.layout
            let target = layout.floatTarget
            let floating = target.contains(drag.point)
            let landing = context.landing(drag.pane, at: drag.point)
            let tint = floating ? Color.mint : Color.accentColor
            ZStack(alignment: .topLeading) {
                let plans = layout.insertions(drag.pane, in: context.initial, standardWidth: context.standardWidth)
                ForEach(plans, id: \.label) { plan in
                    if let line = plan.divider {
                        Rectangle().fill(Color.accentColor.opacity(0.45))
                            .frame(width: line.width, height: line.height)
                            .position(x: line.midX, y: line.midY)
                    }
                }
                if let landing {
                    let rect = landing.frame.insetBy(dx: 2, dy: 2)
                    if let line = landing.divider {
                        Rectangle().fill(tint)
                            .frame(width: line.width, height: line.height)
                            .position(x: line.midX, y: line.midY)
                    }
                    RoundedRectangle(cornerRadius: 6)
                        .fill(tint.opacity(0.20))
                        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(tint, lineWidth: 2) }
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.11), value: rect)
                }
                Label("Float", systemImage: "rectangle.on.rectangle")
                    .frame(width: target.width, height: target.height)
                    .background(floating ? Color.mint : Color(white: 0.14), in: Capsule())
                    .overlay { Capsule().strokeBorder(Color.mint) }
                    .foregroundStyle(floating ? Color.black : Color.white)
                    .position(x: target.midX, y: target.midY)
                VStack(spacing: 3) {
                    Text(drag.pane.rawValue)
                    Text(landing?.label ?? "Move to a panel or Float")
                        .font(.caption).foregroundStyle(tint)
                        .multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.8)
                }
                .frame(width: 200, height: 54)
                .background(Color(white: 0.09), in: .rect(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(tint) }
                .position(x: min(max(drag.point.x, 106), layout.size.width - 106),
                          y: drag.point.y < 90 ? drag.point.y + 62 : drag.point.y - 62)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.4), radius: 5, y: 3)
            .frame(width: layout.size.width, height: layout.size.height)
        }
    }
}
