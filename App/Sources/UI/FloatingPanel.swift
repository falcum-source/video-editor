import SwiftUI

struct FloatingPanel<Content: View>: View {
    let pane: EditorPane
    let area: CGSize
    @Binding var arrangement: PanelArrangement
    let restore: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        FloatingSurface(pane: pane, placement: arrangement.floatingPlacement(for: pane, in: area),
                        front: arrangement.windows.last == pane, bringForward: bringForward,
                        place: place, content: content()) {
            menu
            Button { arrangement.dock(pane) } label: {
                Text("Dock").font(.caption.bold()).frame(width: 50, height: 44)
            }
            .accessibilityLabel("Dock \(pane.rawValue)")
        }
    }

    private func bringForward() {
        guard arrangement.windows.last != pane, arrangement.windows.contains(pane) else { return }
        arrangement.reveal(pane)
    }

    private func place(_ frame: CGRect) {
        guard arrangement.windows.contains(pane) else { return }
        arrangement.place(pane, frame: frame)
    }

    private var menu: some View {
        Menu {
            Menu("Bring to front") {
                ForEach(arrangement.windows, id: \.self) { window in
                    Button(window.rawValue) { arrangement.reveal(window) }
                }
            }
            ForEach(PanelDock.allCases, id: \.self) { target in
                Button("Move to \(target.rawValue)") { arrangement.move(pane, to: target) }
            }
            Divider()
            Button("Restore layout", action: restore)
        } label: {
            Image(systemName: "ellipsis").frame(width: 44, height: 44)
        }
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
    let place: (CGRect) -> Void
    let content: Content
    @ViewBuilder let controls: Controls

    @State private var startedIn: CGSize?
    @GestureState private var motion: FloatingPreview? = nil
    private let slate = Color(red: 0.106, green: 0.118, blue: 0.149)
    private let sky = Color(red: 0.49, green: 0.75, blue: 1)

    var body: some View {
        let frame = placement.frame
        let active = startedIn == placement.area ? motion : nil
        let preview = active?.frame ?? frame
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                title
                controls
            }
            .foregroundStyle(front ? sky : Color.secondary)
            .background(Color.white.opacity(front ? 0.06 : 0.02))
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .bottom, alignment: .trailing, spacing: 0) { resizeHandle }
        }
        .frame(width: frame.width, height: frame.height)
        .background(slate)
        .clipShape(.rect(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(front ? sky.opacity(0.7) : Color.white.opacity(0.18))
                .allowsHitTesting(false)
        }
        // Shadow the fixed silhouette, so moving a live video never requires
        // deriving a new shadow mask from the contents of the window.
        .background {
            RoundedRectangle(cornerRadius: 6)
                .fill(slate)
                .shadow(color: .black.opacity(0.55), radius: front ? 12 : 6, y: 5)
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { bringForward() })
        .overlay(alignment: .topLeading) {
            if active?.resizing == true {
                RoundedRectangle(cornerRadius: 6)
                    .fill(sky.opacity(0.10))
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(sky, lineWidth: 2) }
                    .overlay(alignment: .bottomTrailing) {
                        Text("\(Int(preview.width)) × \(Int(preview.height))")
                            .font(.caption.bold().monospacedDigit())
                            .padding(8)
                            .background(slate, in: .rect(cornerRadius: 5))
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
        Label { Text(pane.rawValue) } icon: { WorkspaceGrip() }
            .font(.footnote.bold())
            .lineLimit(1)
            .padding(.leading, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(drag(resizing: false))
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
            .background(slate, in: .rect(cornerRadius: 6))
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
                startedIn = placement.area
                bringForward()
            }
            .onEnded { value in
                defer { startedIn = nil }
                guard startedIn == placement.area else { return }
                let result = placement.preview(resizing: resizing, delta: value.translation)
                if result.frame != placement.frame { place(result.frame) }
            }
    }

    private func adjust(move: CGSize = .zero, resize: CGSize = .zero) {
        place(placement.target(move: move, resize: resize))
    }
}
