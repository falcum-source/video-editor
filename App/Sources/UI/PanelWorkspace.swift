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
    @State private var focus: EditorPane?
    @State private var overflowSlot: [PanelDock: EditorPane] = [:]
    @ScaledMetric(relativeTo: .caption) private var labelWidth: CGFloat = 72
    @State private var menuCache = PanelMenuCache()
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
                        .simultaneousGesture(TapGesture().onEnded { focus = pane })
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
                FloatingPanel(pane: pane, area: layout.size, arrangement: $arrangement, focus: $focus, restore: restore) {
                    content(pane)
                }
                .zIndex(Double(arrangement.windows.firstIndex(of: pane) ?? 0) + 1)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height)
        .environment(\.focusedPanel, focus)
        .onChange(of: arrangement) { old, next in
            focus = next.focus(after: old, current: focus)
            for dock in overflowSlot.keys where old.groups[dock] != next.groups[dock] {
                overflowSlot[dock] = nil
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: arrangement.groups)
    }

    private func panel(_ dock: PanelDock, pane: EditorPane, height: CGFloat) -> some View {
        let existing = arrangement.usesOriginalHeader(pane)
        let minimum = PanelLayout.contentHeight(pane)
        let available = height - (existing ? 0 : 45)
        // Sequence handles its own scrolling below the pinned header. Only
        // scroll the whole pane if its header would leave no usable target.
        let limit = pane == .sequence ? SequenceViewport.minimumPinned : minimum
        let body = content(pane)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topTrailing) {
                // Keep the menu attached to the header, never over Export
                // or transport controls when an entire panel scrolls.
                if existing { menu(pane, dock: dock) }
            }
        return VStack(spacing: 0) {
            if !existing {
                Color.clear.frame(height: 44)
                Divider()
            }
            if available < limit && minimum > 44 {
                ScrollView { body.frame(height: minimum) }
            } else {
                body
            }
        }
        .background(slate)
        .clipped()
    }

    private func toolbar(_ dock: PanelDock, pane: EditorPane, width: CGFloat) -> some View {
        let snapshot = arrangement
        let tabs = snapshot.visibleTabs(dock, width: width, keeping: overflowSlot[dock])
        let hidden = (snapshot.groups[dock] ?? []).filter { !tabs.contains($0) }
        return HStack(spacing: 0) {
            // A horizontal scroll gesture here competes with PanelTabDrag and
            // can commit a drop when the user is only trying to reveal a tab.
            HStack(spacing: 0) {
                ForEach(tabs, id: \.self) { item in
                    Button {
                        if !hidden.isEmpty && overflowSlot[dock] != tabs.last { overflowSlot[dock] = tabs.last }
                        focus = item
                        select(item)
                    } label: {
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
            if snapshot.hasCloseSlot(dock, width: width, labelWidth: labelWidth) {
                Color.clear.frame(width: 44, height: 44)
                    .overlay {
                        if focus == pane && EditorPane.tools.contains(pane) {
                            PanelCloseButton(pane: pane) {
                                guard focus == pane, arrangement == snapshot else { return }
                                focus = nil
                                arrangement.closeTool(pane)
                            }
                        }
                    }
            }
            menu(pane, dock: dock, hidden: hidden)
        }
        .frame(height: 44)
        .background { WorkspaceStrip() }
    }

    private func menu(_ pane: EditorPane, dock: PanelDock, hidden: [EditorPane] = []) -> some View {
        let panels = arrangement
        let plans = menuCache.plans(for: pane, layout: layout, panels: panels)
        let destinations = panels.destinations.filter { $0 != dock }
        func perform(_ action: () -> Void) {
            guard menuCache.isCurrent(plans, for: pane, panels: arrangement) else { return }
            action()
        }
        return Menu {
            if !hidden.isEmpty {
                Section("More tabs") {
                    ForEach(hidden, id: \.self) { item in
                        Button(item.rawValue) { perform { select(item) } }
                    }
                }
            }
            if EditorPane.tools.contains(pane) {
                Button("Close \(pane.rawValue)", systemImage: "xmark") {
                    perform { focus = nil; arrangement.closeTool(pane) }
                }
            }
            // These are also the escape routes from a cramped or badly placed
            // panel. Keep them ahead of the variable-length destination list.
            Button("Float \(pane.rawValue)", systemImage: "rectangle.on.rectangle") {
                perform { arrangement.float(pane) }
            }
            Button("Restore layout") { perform(restore) }
            Divider()
            if !plans.insertions.isEmpty {
                Menu("Insert") {
                    ForEach(plans.insertions, id: \.label) { plan in
                        Button(plan.label) { perform { arrangement = plan.result } }
                    }
                }
            }
            if !plans.stacks.isEmpty {
                Menu("Stack below") {
                    ForEach(plans.stacks, id: \.label) { plan in
                        Button(plan.label) { perform { arrangement = plan.result } }
                    }
                }
            }
            ForEach(destinations, id: \.self) { target in
                Button("Move to \(target.rawValue)") { perform { arrangement.move(pane, to: target) } }
            }
            Menu("Swap with") {
                ForEach(destinations, id: \.self) { target in
                    if let other = panels.active(target) {
                        Button(other.rawValue) { perform { arrangement.move(pane, to: target, swap: true) } }
                    }
                }
            }
            .disabled(PanelDock.allCases.allSatisfy { $0 == dock || panels.active($0) == nil })
            if !panels.windows.isEmpty {
                Menu("Bring to front") {
                    ForEach(panels.windows, id: \.self) { window in
                        Button(window.rawValue) { perform { focus = window; select(window) } }
                    }
                }
            }
        } label: {
            if hidden.isEmpty {
                WorkspaceIcon(symbol: "ellipsis").foregroundStyle(sky)
            } else {
                HStack(spacing: 3) {
                    Image(systemName: "ellipsis")
                    Text("+\(hidden.count)").monospacedDigit()
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(sky)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .accessibilityElement(children: .ignore)
            }
        }
        .menuOrder(.fixed)
        .accessibilityLabel("\(pane.rawValue) panel menu")
        .accessibilityValue(hidden.isEmpty ? "" : "More tabs, " + hidden.map(\.rawValue).joined(separator: ", "))
        .help(hidden.isEmpty ? "Panel menu" : "More tabs and panel menu")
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
