import SwiftUI

struct FloatingPanel<Content: View>: View {
    let pane: EditorPane
    let area: CGSize
    @Binding var arrangement: PanelArrangement
    let restore: () -> Void
    @ViewBuilder let content: () -> Content

    @GestureState private var movement = CGSize.zero
    @GestureState private var sizing = CGSize.zero
    private let slate = Color(red: 0.106, green: 0.118, blue: 0.149)
    private let sky = Color(red: 0.49, green: 0.75, blue: 1)

    var body: some View {
        let frame = arrangement.frame(for: pane, in: area, move: movement, resize: sizing)
        let front = arrangement.windows.last == pane
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                title
                menu
                Button { arrangement.dock(pane) } label: {
                    Text("Dock").font(.caption.bold()).frame(width: 50, height: 44)
                }
                .accessibilityLabel("Dock \(pane.rawValue)")
            }
            .foregroundStyle(front ? sky : Color.secondary)
            .background(Color.white.opacity(front ? 0.06 : 0.02))
            Divider()
            content()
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
        .shadow(color: .black.opacity(0.55), radius: front ? 14 : 6, y: 5)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { bringForward() })
        .position(x: frame.midX, y: frame.midY)
    }

    private func bringForward() {
        guard arrangement.windows.last != pane, arrangement.windows.contains(pane) else { return }
        arrangement.reveal(pane)
    }

    private var title: some View {
        Label(pane.rawValue, systemImage: "circle.grid.2x2.fill")
            .font(.footnote.bold())
            .lineLimit(1)
            .padding(.leading, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .gesture(drag(resizing: false))
            .accessibilityLabel("Move floating \(pane.rawValue)")
            .accessibilityAction(named: "Move left") { place(move: CGSize(width: -64, height: 0)) }
            .accessibilityAction(named: "Move right") { place(move: CGSize(width: 64, height: 0)) }
            .accessibilityAction(named: "Move up") { place(move: CGSize(width: 0, height: -64)) }
            .accessibilityAction(named: "Move down") { place(move: CGSize(width: 0, height: 64)) }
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
                place(resize: CGSize(width: step, height: step))
            }
    }

    // Global coordinates keep the translation stable as the grip moves with the window.
    private func drag(resizing: Bool) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .updating(resizing ? $sizing : $movement) { value, state, transaction in
                transaction.animation = nil
                state = value.translation
            }
            .onChanged { _ in bringForward() }
            .onEnded { value in
                if resizing { place(resize: value.translation) }
                else { place(move: value.translation) }
            }
    }

    private func place(move: CGSize = .zero, resize: CGSize = .zero) {
        let frame = arrangement.frame(for: pane, in: area, move: move, resize: resize)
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
