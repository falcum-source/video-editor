import SwiftUI

struct PanelWorkspace<Content: View>: View {
    @Binding var arrangement: PanelArrangement
    let rowFraction: CGFloat
    let sideFraction: CGFloat
    let restore: () -> Void
    @ViewBuilder let content: (EditorPane) -> Content

    @GestureState private var movement = CGSize.zero
    @GestureState private var sizing = CGSize.zero
    private let slate = Color(red: 0.106, green: 0.118, blue: 0.149)
    private let sky = Color(red: 0.49, green: 0.75, blue: 1)

    var body: some View {
        GeometryReader { area in
            let top = PanelDock.allCases.filter { $0 != .bottom && arrangement.active($0) != nil }
            let bottom = arrangement.active(.bottom) != nil
            let width = area.size.width - 3 * CGFloat(max(0, top.count - 1))
            let side = min(max(208, width * sideFraction), width / 3)
            VStack(spacing: 3) {
                if !top.isEmpty {
                    HStack(spacing: 3) {
                        ForEach(top, id: \.self) { dock in
                            panel(dock)
                                .frame(width: top.count > 1 && top.contains(.centre) && dock != .centre ? side : nil)
                        }
                    }
                    .frame(height: bottom ? area.size.height * rowFraction : nil)
                }
                if bottom { panel(.bottom) }
            }
            .background(Color(red: 0.058, green: 0.065, blue: 0.086))
            if arrangement.floating { floating(in: area.size) }
        }
    }

    @ViewBuilder
    private func panel(_ dock: PanelDock) -> some View {
        if let pane = arrangement.active(dock) {
            let existing = arrangement.usesOriginalHeader(pane)
            VStack(spacing: 0) {
                if !existing {
                    toolbar(dock, pane: pane)
                    Divider()
                }
                content(pane)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .modifier(PanelDrop(swap: true, dock: dock, arrangement: $arrangement))
            }
            .background(slate)
            .overlay(alignment: .topTrailing) {
                if existing { menu(pane, dock: dock) }
            }
            .clipped()
        }
    }

    private func toolbar(_ dock: PanelDock, pane: EditorPane) -> some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(arrangement.groups[dock] ?? [], id: \.self) { item in
                        Button { arrangement.reveal(item) } label: {
                            Text(item.rawValue)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .frame(minWidth: 44, minHeight: 44)
                                .background(item == pane ? Color.white.opacity(0.06) : Color.clear)
                                .overlay(alignment: .bottom) {
                                    if item == pane { Rectangle().fill(sky).frame(height: 2) }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(item == pane ? .isSelected : [])
                        .accessibilityHint("Drag onto a tab bar to group or a panel to swap.")
                        .draggable(item.transfer)
                    }
                }
            }
            menu(pane, dock: dock)
        }
        .frame(height: 44)
        .modifier(PanelDrop(swap: false, dock: dock, arrangement: $arrangement))
    }

    private func menu(_ pane: EditorPane, dock: PanelDock) -> some View {
        Menu {
            ForEach(PanelDock.allCases.filter { $0 != dock }, id: \.self) { target in
                Button("Move to \(target.rawValue)") { arrangement.move(pane, to: target) }
            }
            Menu("Swap with") {
                ForEach(PanelDock.allCases.filter { $0 != dock }, id: \.self) { target in
                    if let other = arrangement.active(target) {
                        Button(other.rawValue) { arrangement.move(pane, to: target, swap: true) }
                    }
                }
            }
            .disabled(PanelDock.allCases.allSatisfy { $0 == dock || arrangement.active($0) == nil })
            Divider()
            if arrangement.floating {
                Button("Dock Effect Controls") { arrangement.dockControls() }
            } else {
                Button("Float Effect Controls") { arrangement.floatControls() }
            }
            Button("Restore layout", action: restore)
        } label: {
            Image(systemName: "ellipsis").foregroundStyle(sky).frame(width: 44, height: 44)
        }
        .accessibilityLabel("\(pane.rawValue) panel menu")
    }

    private func floating(in area: CGSize) -> some View {
        let frame = arrangement.frame(in: area, move: movement, resize: sizing)
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                Label("Effect Controls", systemImage: "circle.grid.2x2.fill")
                    .font(.footnote.bold())
                    .padding(.leading, 10)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(coordinateSpace: .global)
                        .updating($movement) { value, state, _ in state = value.translation }
                        .onEnded { value in arrangement.floatingFrame = arrangement.frame(in: area, move: value.translation) })
                    .accessibilityLabel("Move floating Effect Controls")
                    .accessibilityAction(named: "Move left") { arrangement.floatingFrame = CGRect(origin: .zero, size: frame.size) }
                    .accessibilityAction(named: "Move right") {
                        arrangement.floatingFrame = CGRect(x: area.width - frame.width, y: 0, width: frame.width, height: frame.height)
                    }
                Button { arrangement.dockControls() } label: {
                    Text("Dock").font(.caption.bold()).frame(width: 50, height: 44)
                }
                .accessibilityLabel("Dock Effect Controls")
            }
            Divider()
            content(.controls)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack {
                Spacer()
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .foregroundStyle(sky)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(coordinateSpace: .global)
                        .updating($sizing) { value, state, _ in state = value.translation }
                        .onEnded { value in arrangement.floatingFrame = arrangement.frame(in: area, resize: value.translation) })
                    .accessibilityLabel("Resize floating Effect Controls")
                    .accessibilityAdjustableAction { direction in
                        let step: CGFloat = direction == .increment ? 44 : -44
                        arrangement.floatingFrame = arrangement.frame(in: area, resize: CGSize(width: step, height: step))
                    }
            }
        }
        .frame(width: frame.width, height: frame.height)
        .background(slate)
        .clipShape(.rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(sky.opacity(0.65)).allowsHitTesting(false) }
        .shadow(color: .black.opacity(0.55), radius: 14, y: 6)
        .position(x: frame.midX, y: frame.midY)
    }
}

private struct PanelDrop: ViewModifier {
    let swap: Bool
    let dock: PanelDock
    @Binding var arrangement: PanelArrangement
    @State private var hovering = false

    func body(content: Content) -> some View {
        content.contentShape(Rectangle())
            .overlay {
                if hovering {
                    ZStack {
                        Color.blue.opacity(0.16)
                        Rectangle().strokeBorder(.blue, lineWidth: 2)
                        if swap && arrangement.active(dock).map({ arrangement.usesOriginalHeader($0) }) == true {
                            VStack {
                                Text("Group").frame(height: 44)
                                Divider()
                                Text("Swap").frame(maxHeight: .infinity)
                            }
                            .font(.caption.bold())
                        } else {
                            Text(swap ? "Swap" : "Group").font(.caption.bold()).padding(6).background(.thinMaterial)
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
            .dropDestination(for: String.self) { items, location in
                guard let pane = EditorPane.dragged(items) else { return false }
                let header = arrangement.active(dock).map { arrangement.usesOriginalHeader($0) } == true && location.y < 44
                arrangement.move(pane, to: dock, swap: swap && !header)
                return true
            } isTargeted: { hovering = $0 }
    }
}

struct PanelTabDrag: ViewModifier {
    let pane: EditorPane?

    func body(content: Content) -> some View {
        if let pane { content.draggable(pane.transfer) }
        else { content }
    }
}

struct PanelToolbar: ViewModifier {
    let scroll: Bool

    func body(content: Content) -> some View {
        if scroll {
            GeometryReader { area in
                ScrollView(.horizontal, showsIndicators: false) {
                    content.frame(minWidth: area.size.width)
                }
            }
            .frame(height: 44)
        } else {
            content
        }
    }
}
