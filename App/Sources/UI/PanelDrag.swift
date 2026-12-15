import Combine
import SwiftUI

// Only the overlay observes pointer updates. The player, timeline and saved layout
// stay untouched until a valid drop.
private final class PanelPointer: ObservableObject {
    struct Drag {
        let id: UUID
        let pane: EditorPane
        let map: PanelLayout.DropMap
        var point: CGPoint
    }

    @Published var drag: Drag?
}

private struct PanelDragContext {
    let pointer: PanelPointer
    let layout: PanelLayout
    let initial: PanelArrangement
    let standardWidth: CGFloat?
    let commit: (PanelArrangement) -> Void

    func begin(_ pane: EditorPane, at point: CGPoint, id: UUID) {
        let map = layout.dropMap(pane, in: initial, standardWidth: standardWidth)
        pointer.drag = PanelPointer.Drag(id: id, pane: pane, map: map, point: point)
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
            .onChange(of: layout) { _, _ in pointer.drag = nil }
            .onChange(of: standardWidth) { _, _ in pointer.drag = nil }
            .onChange(of: initial) { _, _ in pointer.drag = nil }
            .onChange(of: enabled) { _, _ in pointer.drag = nil }
    }
}

struct PanelTabDrag: ViewModifier {
    let pane: EditorPane?
    var fallback: String? = nil
    @Environment(\.panelDrag) private var context
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var moving = false
    @State private var tracking: UUID?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let pane, let context, context.initial.dock(of: pane) != nil {
            content
                .simultaneousGesture(DragGesture(minimumDistance: 8, coordinateSpace: .named("panelWorkspace"))
                    .updating($moving) { _, active, _ in active = true }
                    .onChanged { value in
                        let pointer = context.pointer
                        if let tracking {
                            // A second grip or a cancelled drag cannot take over a new preview.
                            if pointer.drag?.id == tracking { pointer.drag?.point = value.location }
                        } else {
                            let id = UUID()
                            tracking = id
                            guard pointer.drag == nil else { return }
                            context.begin(pane, at: value.location, id: id)
                        }
                    }
                    .onEnded { value in
                        guard let drag = finish(context.pointer) else { return }
                        if let drop = drag.map.landing(at: value.location) {
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                                context.commit(drop.result)
                            }
                        }
                    })
                .onChange(of: moving) { _, active in
                    if !active { _ = finish(context.pointer) }
                }
                .onDisappear { _ = finish(context.pointer) }
        } else if context == nil, let fallback {
            content.draggable(fallback)
        } else {
            content
        }
    }

    private func finish(_ pointer: PanelPointer) -> PanelPointer.Drag? {
        defer { tracking = nil }
        guard let drag = pointer.drag, drag.id == tracking else { return nil }
        pointer.drag = nil
        return drag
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
            let landing = drag.map.landing(at: drag.point)
            let tint = floating ? Color.mint : Color(red: 0.49, green: 0.75, blue: 1)
            ZStack(alignment: .topLeading) {
                ForEach(drag.map.insertions, id: \.label) { plan in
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
                        .fill(tint.opacity(0.16))
                        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(tint, lineWidth: 2) }
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: rect)
                }
                Label("Float", systemImage: "rectangle.on.rectangle")
                    .frame(width: target.width, height: target.height)
                    .background(floating ? Color.mint : Color(red: 0.12, green: 0.14, blue: 0.18), in: .rect(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.mint) }
                    .foregroundStyle(floating ? Color.black : Color.white)
                    .position(x: target.midX, y: target.midY)
                VStack(spacing: 3) {
                    Text(drag.pane.rawValue)
                    Text(landing?.label ?? "Move to a panel or Float")
                        .font(.caption).foregroundStyle(tint)
                        .multilineTextAlignment(.center).lineLimit(2).minimumScaleFactor(0.8)
                }
                .frame(width: 200, height: 54)
                .background(Color(red: 0.106, green: 0.118, blue: 0.149), in: .rect(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(tint) }
                .shadow(color: .black.opacity(0.4), radius: 5, y: 3)
                .offset(y: drag.point.y < 90 ? 62 : -62)
                .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: drag.point.y < 90)
                .position(x: min(max(drag.point.x, 106), layout.size.width - 106), y: drag.point.y)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.white)
            .frame(width: layout.size.width, height: layout.size.height)
        }
    }
}
