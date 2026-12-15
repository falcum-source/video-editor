import SwiftUI

struct PanelWorkspace<Content: View>: View {
    @Binding var arrangement: PanelArrangement
    let layout: PanelLayout
    @Binding var monitorPercent: Int
    @Binding var browserPercent: Int
    let resizingEnabled: Bool
    let restore: () -> Void
    @ViewBuilder let content: (EditorPane) -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let slate = Color(red: 0.106, green: 0.118, blue: 0.149)
    private let sky = Color(red: 0.49, green: 0.75, blue: 1)

    var body: some View {
        let frames = layout.frames(arrangement)
        ZStack(alignment: .topLeading) {
            Color(red: 0.058, green: 0.065, blue: 0.086)
            // Track panels by identity so the player and timeline glide between slots.
            ForEach(EditorPane.allCases, id: \.self) { pane in
                if let dock = arrangement.dock(of: pane), arrangement.active(dock) == pane, let rect = frames[dock] {
                    panel(dock, pane: pane, height: rect.height)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                }
            }
            // The scroll position belongs to the dock even when selecting a different pane.
            // Keep the content keyed by pane so moving the player preserves its surface.
            ForEach(PanelDock.allCases, id: \.self) { dock in
                if let pane = arrangement.active(dock), !arrangement.usesOriginalHeader(pane), let rect = frames[dock] {
                    toolbar(dock, pane: pane, width: rect.width)
                        .frame(width: rect.width)
                        .position(x: rect.midX, y: rect.minY + 22)
                }
            }
            if resizingEnabled {
                PanelDividers(layout: layout, panels: arrangement, monitorPercent: $monitorPercent,
                              browserPercent: $browserPercent)
            }
            ForEach(arrangement.windows, id: \.self) { pane in
                FloatingPanel(pane: pane, area: layout.size, arrangement: $arrangement, restore: restore) {
                    content(pane)
                }
                .zIndex(Double(arrangement.windows.firstIndex(of: pane) ?? 0) + 1)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height)
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: arrangement.groups)
    }

    private func panel(_ dock: PanelDock, pane: EditorPane, height: CGFloat) -> some View {
        let existing = arrangement.usesOriginalHeader(pane)
        let minimum = PanelLayout.contentHeight(pane)
        return VStack(spacing: 0) {
            if !existing {
                Color.clear.frame(height: 44)
                Divider()
            }
            if height - (existing ? 0 : 45) < minimum && minimum > 44 {
                ScrollView {
                    content(pane).frame(maxWidth: .infinity).frame(height: minimum)
                }
            } else {
                content(pane).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(slate)
        .overlay(alignment: .topTrailing) {
            if existing { menu(pane, dock: dock) }
        }
        .clipped()
    }

    private func toolbar(_ dock: PanelDock, pane: EditorPane, width: CGFloat) -> some View {
        let tabs = arrangement.groups[dock] ?? []
        return HStack(spacing: 0) {
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        ForEach(tabs, id: \.self) { item in
                            Button { arrangement.reveal(item) } label: {
                                WorkspaceTab(title: item.rawValue, selected: item == pane)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(item.rawValue)
                            .accessibilityAddTraits(item == pane ? .isSelected : [])
                            .accessibilityHint("Drag to a divider to insert, a tab bar to group or a panel to swap.")
                            .modifier(PanelTabDrag(pane: item))
                            .id(item)
                        }
                    }
                }
                // Omit the anchor so already visible tabs stay under the finger.
                .onChange(of: pane, initial: true) { _, selected in reader.scrollTo(selected) }
                .onChange(of: tabs) { _, _ in reader.scrollTo(pane) }
                .onChange(of: width) { _, _ in reader.scrollTo(pane) }
            }
            menu(pane, dock: dock)
        }
        .frame(height: 44)
        .background(Studio.canvas)
    }

    private func menu(_ pane: EditorPane, dock: PanelDock) -> some View {
        let options = layout.insertions(pane, in: arrangement)
        return Menu {
            if !options.isEmpty {
                Menu("Insert") {
                    ForEach(options, id: \.label) { plan in
                        Button(plan.label) { arrangement = plan.result }
                    }
                }
            }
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
            Button("Float \(pane.rawValue)", systemImage: "rectangle.on.rectangle") {
                arrangement.float(pane)
            }
            if !arrangement.windows.isEmpty {
                Menu("Bring to front") {
                    ForEach(arrangement.windows, id: \.self) { window in
                        Button(window.rawValue) { arrangement.reveal(window) }
                    }
                }
            }
            Button("Restore layout", action: restore)
        } label: {
            Image(systemName: "ellipsis").foregroundStyle(sky).frame(width: 44, height: 44)
        }
        .accessibilityLabel("\(pane.rawValue) panel menu")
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
