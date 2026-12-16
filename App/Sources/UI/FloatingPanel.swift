import SwiftUI

struct FloatingPanel<Content: View>: View {
    let pane: EditorPane
    let area: CGSize
    @Binding var arrangement: PanelArrangement
    @Binding var focus: EditorPane?
    let restore: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        let snapshot = arrangement
        return FloatingSurface(pane: pane, placement: arrangement.floatingPlacement(for: pane, in: area),
                        front: arrangement.windows.last == pane, bringForward: bringForward,
                        place: place, content: content()) {
            if EditorPane.tools.contains(pane) {
                Color.clear.frame(width: 44, height: 44)
                    .overlay {
                        if focus == pane {
                            PanelCloseButton(pane: pane) {
                                guard focus == pane else { return }
                                perform(from: snapshot) { focus = nil; arrangement.closeTool(pane) }
                            }
                        }
                    }
            }
            menu(snapshot)
            Button { perform(from: snapshot) { arrangement.dock(pane) } } label: {
                Color.clear
                    .frame(width: 50, height: 44)
                    .overlay { Text("Dock").font(.caption.bold()).lineLimit(1).minimumScaleFactor(0.4) }
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .ignore)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dock \(pane.rawValue)")
            .accessibilityIdentifier("panel.dock.\(pane.rawValue)")
        }
    }

    private func perform(from snapshot: PanelArrangement, _ action: () -> Void) {
        guard arrangement.acceptsWindowAction(pane, from: snapshot) else { return }
        action()
    }

    private func bringForward() {
        guard arrangement.windows.contains(pane) else { return }
        focus = pane
        if arrangement.windows.last != pane { arrangement.reveal(pane) }
    }

    private func place(_ frame: CGRect, from start: FloatingPlacement) {
        var next = arrangement
        next.place(pane, frame: frame, from: start, in: area)
        if next != arrangement { arrangement = next }
    }

    private func menu(_ snapshot: PanelArrangement) -> some View {
        Menu {
            if EditorPane.tools.contains(pane) {
                Button("Close \(pane.rawValue)", systemImage: "xmark") {
                    perform(from: snapshot) { focus = nil; arrangement.closeTool(pane) }
                }
            }
            Menu("Bring to front") {
                ForEach(snapshot.windows, id: \.self) { window in
                    Button(window.rawValue) {
                        perform(from: snapshot) { focus = window; arrangement.reveal(window) }
                    }
                }
            }
            ForEach(snapshot.destinations, id: \.self) { target in
                Button("Move to \(target.rawValue)") {
                    perform(from: snapshot) { arrangement.move(pane, to: target) }
                }
            }
            Divider()
            Button("Restore layout") { perform(from: snapshot, restore) }
        } label: {
            WorkspaceIcon(symbol: "ellipsis")
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Floating \(pane.rawValue) menu")
    }
}

// Gesture updates stay outside the content builder and the saved layout binding.
// Only the transform or resize outline follows the pointer until the drop.
private struct FloatingSurface<Content: View, Controls: View>: View {
    let pane: EditorPane
    let placement: FloatingPlacement
    let front: Bool
    let bringForward: () -> Void
    let place: (CGRect, FloatingPlacement) -> Void
    let content: Content
    @ViewBuilder let controls: Controls

    @State private var startedIn: FloatingPlacement?
    @GestureState private var motion: FloatingPreview? = nil
    private let slate = WorkspaceStrip.surface
    private let sky = Color(red: 0.49, green: 0.75, blue: 1)

    var body: some View {
        let frame = placement.frame
        let active = startedIn == placement ? motion : nil
        let preview = active?.frame ?? frame
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                title
                controls
            }
            .foregroundStyle(front ? sky : Color.secondary)
            .frame(height: 44)
            .layoutPriority(1)
            .background { WorkspaceStrip() }
            if pane == .sequence || pane == .program {
                // A UIKit timeline inside a SwiftUI scroll view needs its actual
                // viewport height. Keep the 44-point resize target off the ruler.
                if pane == .program && frame.height - 88 < PanelLayout.contentHeight(.program) {
                    ScrollView { content.frame(height: PanelLayout.contentHeight(.program)) }
                } else {
                    content.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                resizeHandle.frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                content
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    .safeAreaInset(edge: .bottom, alignment: .trailing, spacing: 0) { resizeHandle }
                    .clipped()
            }
        }
        .frame(width: frame.width, height: frame.height)
        .background(slate)
        .clipped()
        .overlay {
            Rectangle()
                .strokeBorder(front ? Color.white.opacity(0.24) : WorkspaceStrip.edge)
                .allowsHitTesting(false)
        }
        // Shadow the fixed silhouette, so moving a live video never requires
        // deriving a new shadow mask from the contents of the window.
        .background {
            Rectangle()
                .fill(slate)
                .shadow(color: .black.opacity(0.55), radius: front ? 12 : 6, y: 5)
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { bringForward() })
        // The entire window can gain focus, but the grip and its buttons
        // must remain separate controls in the accessibility tree.
        .accessibilityElement(children: .contain)
        .overlay(alignment: .topLeading) {
            if active?.resizing == true {
                Rectangle()
                    .fill(sky.opacity(0.10))
                    .overlay { Rectangle().strokeBorder(sky, lineWidth: 2) }
                    .overlay(alignment: .bottomTrailing) {
                        Text("\(Int(preview.width)) × \(Int(preview.height))")
                            .font(.caption.bold().monospacedDigit())
                            .padding(8)
                            .background(slate)
                            .padding(6)
                    }
                    .frame(width: preview.width, height: preview.height)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .offset(x: preview.minX - frame.minX, y: preview.minY - frame.minY)
        .position(x: frame.midX, y: frame.midY)
        .onChange(of: motion == nil) { _, ended in
            if ended { startedIn = nil }
        }
    }

    private var title: some View {
        WorkspaceTab(title: pane.rawValue, selected: true, adaptivePane: pane)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(drag(resizing: false))
            .help(pane.rawValue)
            .accessibilityLabel("Move floating \(pane.rawValue)")
            .accessibilityAction(named: "Move left") { adjust(move: CGSize(width: -64, height: 0)) }
            .accessibilityAction(named: "Move right") { adjust(move: CGSize(width: 64, height: 0)) }
            .accessibilityAction(named: "Move up") { adjust(move: CGSize(width: 0, height: -64)) }
            .accessibilityAction(named: "Move down") { adjust(move: CGSize(width: 0, height: 64)) }
    }

    private var resizeHandle: some View {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.footnote.bold())
            .foregroundStyle(sky)
            .frame(width: 44, height: 44)
            .background(slate)
            .contentShape(Rectangle())
            .gesture(drag(resizing: true))
            .accessibilityLabel("Resize floating \(pane.rawValue)")
            .accessibilityAdjustableAction { direction in
                let step: CGFloat = direction == .increment ? 44 : -44
                adjust(resize: CGSize(width: step, height: step))
            }
    }

    // Global coordinates keep the translation stable as the grip moves with the window.
    private func drag(resizing: Bool) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .updating($motion) { value, state, transaction in
                // Once a window reaches the screen edge, further outward motion
                // needn't redraw it. Always compare against the original translation.
                let next = placement.preview(resizing: resizing, delta: value.translation)
                guard next != state else { return }
                transaction.animation = nil
                transaction.disablesAnimations = true
                state = next
            }
            .onChanged { _ in
                guard startedIn == nil else { return }
                startedIn = placement
                bringForward()
            }
            .onEnded { value in
                defer { startedIn = nil }
                guard startedIn == placement else { return }
                let result = placement.preview(resizing: resizing, delta: value.translation)
                if result.frame != placement.frame { place(result.frame, placement) }
            }
    }

    private func adjust(move: CGSize = .zero, resize: CGSize = .zero) {
        place(placement.target(move: move, resize: resize), placement)
    }
}
