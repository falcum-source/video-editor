import SwiftUI

struct PanelWorkspace<Content: View>: View {
    @Binding var arrangement: PanelArrangement
    let layout: PanelLayout
    @Binding var monitorPercent: Int
    @Binding var browserPercent: Int
    let resizingEnabled: Bool
    let restore: () -> Void
    let select: (EditorPane) -> Void
    @ViewBuilder let content: (EditorPane) -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let slate = WorkspaceStrip.surface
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
            // The tab strip stays mounted when selecting a different pane.
            // Keep the content keyed by pane so moving the player preserves its surface.
            ForEach(PanelDock.allCases, id: \.self) { dock in
                if let pane = arrangement.active(dock), !arrangement.usesOriginalHeader(pane), let rect = frames[dock] {
                    toolbar(dock, pane: pane, width: rect.width)
                        .frame(width: rect.width)
                        .position(x: rect.midX, y: rect.minY + 22)
                }
            }
            if resizingEnabled {
                ForEach(arrangement.columns, id: \.self) { top in
                    if arrangement.column(top).count == 2, let rect = frames[top] {
                        PanelResizeGrip(split: PanelSplit(direction: .stack(top), layout: layout, panels: arrangement),
                                        percent: Binding(get: { arrangement.stackPercent(top) },
                                                         set: { arrangement.setStackPercent($0, for: top) }),
                                        columnWidth: rect.width)
                    }
                }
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
        let tabs = arrangement.visibleTabs(dock, width: width)
        return HStack(spacing: 0) {
            // A horizontal scroll gesture here competes with PanelTabDrag and
            // can commit a drop when the user is only trying to reveal a tab.
            HStack(spacing: 0) {
                ForEach(tabs, id: \.self) { item in
                    Button { select(item) } label: {
                        WorkspaceTab(title: item.rawValue, selected: item == pane, adaptivePane: item)
                    }
                    .buttonStyle(.plain)
                    .help(item.rawValue)
                    .accessibilityLabel(item.rawValue)
                    .accessibilityAddTraits(item == pane ? .isSelected : [])
                    .accessibilityHint("Drag to a divider to insert, a tab bar to group or a panel to swap.")
                    .modifier(PanelTabDrag(pane: item))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            menu(pane, dock: dock, overflow: tabs.count < (arrangement.groups[dock]?.count ?? 0))
        }
        .frame(height: 44)
        .background { WorkspaceStrip() }
    }

    private struct StackOption {
        let label: String
        let result: PanelArrangement
    }

    private func menu(_ pane: EditorPane, dock: PanelDock, overflow: Bool = false) -> some View {
        let options = layout.insertions(pane, in: arrangement)
        let stackPlans = arrangement.columns.compactMap { top -> StackOption? in
            var next = arrangement
            guard next.stack(pane, below: top) != nil, let upper = next.active(top) else { return nil }
            return StackOption(label: upper.rawValue, result: next)
        }
        return Menu {
            if overflow {
                Section("Tabs") {
                    ForEach(arrangement.groups[dock] ?? [], id: \.self) { item in
                        Button(item.rawValue) { select(item) }
                            .disabled(item == pane)
                    }
                }
            }
            if !options.isEmpty {
                Menu("Insert") {
                    ForEach(options, id: \.label) { plan in
                        Button(plan.label) { arrangement = plan.result }
                    }
                }
            }
            if !stackPlans.isEmpty {
                Menu("Stack below") {
                    ForEach(stackPlans, id: \.label) { plan in
                        Button(plan.label) { arrangement = plan.result }
                    }
                }
            }
            ForEach(arrangement.destinations.filter { $0 != dock }, id: \.self) { target in
                Button("Move to \(target.rawValue)") { arrangement.move(pane, to: target) }
            }
            Menu("Swap with") {
                ForEach(arrangement.destinations.filter { $0 != dock }, id: \.self) { target in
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
            if EditorPane.tools.contains(pane) {
                Button("Close \(pane.rawValue)", systemImage: "xmark") { arrangement.closeTool(pane) }
            }
            if !arrangement.windows.isEmpty {
                Menu("Bring to front") {
                    ForEach(arrangement.windows, id: \.self) { window in
                        Button(window.rawValue) { select(window) }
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

/// Keep a grip out of the native scroll recognizer. Otherwise revealing a tool
/// by swiping the title can also drop the panel on the neighbouring tab.
struct PanelToolbar<Tools: View>: View {
    let pane: EditorPane
    let originalHeader: Bool
    @ViewBuilder let tools: (CGFloat) -> Tools

    var body: some View {
        HStack(spacing: 0) {
            if originalHeader {
                WorkspaceTab(title: pane.rawValue, selected: true, adaptivePane: pane)
                    .modifier(PanelTabDrag(pane: pane))
                    .accessibilityLabel("Move \(pane.rawValue)")
                    .accessibilityHint("Drag onto another panel or use the Layout menu.")
                    .accessibilityAddTraits(.isHeader)
                    .help(pane.rawValue)
                    .layoutPriority(1)
            }
            GeometryReader { area in
                ScrollView(.horizontal, showsIndicators: false) {
                    tools(area.size.width)
                        .frame(minWidth: area.size.width, minHeight: 44, alignment: .trailing)
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .accessibilityIdentifier("panel.tools." + pane.rawValue)
            }
            .frame(minWidth: 44)
        }
        .frame(height: 44)
        .padding(.trailing, originalHeader ? 44 : 0)
    }
}
