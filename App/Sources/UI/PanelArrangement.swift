import Foundation

enum EditorPane: String, Codable, CaseIterable {
    case project = "Project", effects = "Effects", controls = "Effect Controls"
    case program = "Program", sequence = "Sequence"
    case source = "Source"
    case colour = "Colour", mixer = "Audio Track Mixer", captions = "Captions", transcript = "Transcript"

    // Workspaces saved before the optional tools existed must not open extra
    // floating windows. Only the original five panes are required.
    static let required: [Self] = [.project, .effects, .controls, .program, .sequence]
    static let tools: [Self] = [.source, .colour, .mixer, .captions, .transcript]
}

enum PanelDock: String, Codable, CaseIterable {
    case left = "Left", innerLeft = "Inner left", centre = "Centre", innerRight = "Inner right", right = "Right"
    case middle = "Middle row", bottom = "Bottom"
    // A fourth column can have its own lower panel even when the first
    // column already has two panes. It never forms a sixth column.
    case lower = "Lower pane"

    static let columns: [PanelDock] = [.left, .innerLeft, .centre, .innerRight, .right]
    static let slots = columns + [PanelDock.lower]
}

struct PanelArrangement: Codable, Equatable {
    private(set) var groups: [PanelDock: [EditorPane]] = [
        .left: [.project, .effects], .centre: [.program], .right: [.controls], .bottom: [.sequence]
    ]
    private var selected: [PanelDock: EditorPane] = [:]
    // Both halves still own independent tab groups. Never infer a stack from
    // the selected tab or the size of the device.
    private var lowerDocks: [PanelDock: PanelDock]?
    private var stackPercents: [PanelDock: Int]?
    private struct StackReturn: Codable, Equatable {
        let upper: PanelDock
        let lower: PanelDock
        let first: Bool
        let otherTabs: [EditorPane]
        let percent: Int?
    }
    private var stackReturns: [EditorPane: StackReturn]?
    private var stackingOrder: [EditorPane]?
    private var origins: [EditorPane: PanelDock]?
    private var frames: [EditorPane: CGRect]?

    // Keep layouts saved when only Effect Controls could float.
    private var returnDock: PanelDock?
    private var floatingFrame: CGRect?

    var windows: [EditorPane] {
        stackingOrder ?? EditorPane.required.filter { dock(of: $0) == nil }
    }

    var floating: Bool { dock(of: .controls) == nil }

    var destinations: [PanelDock] {
        PanelDock.allCases.filter { $0 != .lower || active(.lower) != nil }
    }

    var hasTools: Bool {
        groups.values.contains(where: { !$0.allSatisfy(EditorPane.required.contains) }) ||
            windows.contains(where: EditorPane.tools.contains)
    }

    func isVisible(_ pane: EditorPane) -> Bool {
        if let source = dock(of: pane) { return active(source) == pane }
        return windows.contains(pane)
    }

    /// Opening a panel from Layout reuses its group, even after the whole
    /// stack has been moved. A closed tool rejoins its sibling when possible.
    mutating func showTool(_ pane: EditorPane) {
        guard EditorPane.tools.contains(pane) else { return }
        if dock(of: pane) != nil || windows.contains(pane) {
            reveal(pane)
            return
        }
        let partner: EditorPane
        switch pane {
        case .source: partner = .controls
        case .colour: partner = .mixer
        case .mixer: partner = .colour
        case .captions: partner = .transcript
        case .transcript: partner = .captions
        default: return
        }
        move(pane, to: dock(of: partner) ?? .right)
    }

    /// Keep a full-width tab hit target. Overflow is reachable from the
    /// adjacent panel menu, without a scroll gesture competing with a drag.
    func visibleTabs(_ dock: PanelDock, width: CGFloat, keeping last: EditorPane? = nil) -> [EditorPane] {
        let items = groups[dock] ?? []
        let capacity = max(1, Int(max(0, width - 44) / 44))
        guard items.count > capacity, let chosen = active(dock) else { return items }
        // The last slot can reveal a tab from the overflow menu. Keep that
        // target when tapping a neighbour, so the user can switch back.
        let fixed = items.prefix(capacity - 1)
        if !fixed.contains(chosen) { return Array(fixed) + [chosen] }
        if let last, items.contains(last), !fixed.contains(last) { return Array(fixed) + [last] }
        return Array(items.prefix(capacity))
    }

    /// Reserve the slot for the whole group, never only for its active tab.
    /// Leave room for readable names and prefer the menu over hiding a tab.
    func hasCloseSlot(_ dock: PanelDock, width: CGFloat, labelWidth: CGFloat) -> Bool {
        guard let items = groups[dock], items.contains(where: EditorPane.tools.contains) else { return false }
        return width >= 88 + CGFloat(items.count) * max(44, labelWidth)
    }

    /// A tap on a window's menu can also bring it forward. Other layout
    /// changes invalidate its actions, including Move after a window closed.
    func acceptsWindowAction(_ pane: EditorPane, from snapshot: Self) -> Bool {
        guard windows.contains(pane), snapshot.windows.contains(pane) else { return false }
        if self == snapshot { return true }
        var raised = snapshot
        raised.reveal(pane)
        return self == raised
    }

    /// Selecting a sibling or opening a new tool from Layout can happen
    /// outside its tab strip. Never arm a second close under the same finger.
    func focus(after old: Self, current: EditorPane?) -> EditorPane? {
        if let front = windows.last, !old.windows.contains(front) { return front }
        if old.groups == groups {
            for dock in PanelDock.allCases where old.active(dock) != active(dock) { return active(dock) }
        }
        return current.flatMap { isVisible($0) ? $0 : nil }
    }

    mutating func closeTool(_ pane: EditorPane) {
        guard EditorPane.tools.contains(pane) else { return }
        if let source = dock(of: pane) {
            groups[source]?.removeAll { $0 == pane }
            if selected[source] == pane { selected[source] = nil }
            removeEmptyStacks()
        } else {
            stackingOrder = windows.filter { $0 != pane }
        }
        origins?[pane] = nil
        forgetStack(pane)
    }

    func dock(of pane: EditorPane) -> PanelDock? {
        PanelDock.allCases.first { groups[$0]?.contains(pane) == true }
    }

    func active(_ dock: PanelDock) -> EditorPane? {
        if let current = selected[dock], groups[dock]?.contains(current) == true { return current }
        return groups[dock]?.first
    }

    func usesOriginalHeader(_ pane: EditorPane) -> Bool {
        guard pane == .program || pane == .sequence, let source = dock(of: pane) else { return false }
        return groups[source]?.count == 1
    }

    mutating func reveal(_ pane: EditorPane) {
        if let dock = dock(of: pane) {
            selected[dock] = pane
        } else if windows.last != pane {
            stackingOrder = windows.filter { $0 != pane } + [pane]
        }
    }

    mutating func move(_ pane: EditorPane, to requested: PanelDock, swap: Bool = false) {
        // A floating lower pane may have outlived its former stack.
        let target: PanelDock = requested == .lower && active(.lower) == nil ? .right : requested
        let source = dock(of: pane)
        if source != target {
            if let source {
                groups[source]?.removeAll { $0 == pane }
                if swap, let other = active(target) {
                    groups[target]?.removeAll { $0 == other }
                    groups[source, default: []].append(other)
                    selected[source] = other
                }
            } else {
                stackingOrder = windows.filter { $0 != pane }
                forgetStack(pane)
            }
            groups[target, default: []].append(pane)
        }
        reveal(pane)
        removeEmptyStacks()
    }

    var columns: [PanelDock] {
        PanelDock.columns.filter { active($0) != nil && lowerDocks?.values.contains($0) != true }
    }

    func column(_ dock: PanelDock) -> [PanelDock] {
        if let lower = lowerDocks?[dock] { return [dock, lower] }
        return [dock]
    }

    func stackPercent(_ upper: PanelDock) -> Int { stackPercents?[upper] ?? 52 }

    mutating func setStackPercent(_ value: Int, for upper: PanelDock) {
        guard lowerDocks?[upper] != nil else { return }
        if stackPercents == nil { stackPercents = [:] }
        stackPercents?[upper] = min(70, max(30, value))
    }

    private mutating func removeEmptyStacks() {
        guard let pairs = lowerDocks else { return }
        for (upper, lower) in pairs where active(upper) == nil || active(lower) == nil {
            // The spare slot holding the lower group can be on the opposite
            // side of Program. Keep it in the same column when the top leaves.
            if active(upper) == nil, active(lower) != nil {
                groups[upper] = groups[lower]
                selected[upper] = selected[lower]
                groups[lower] = nil
                selected[lower] = nil
                for pane in windows where origins?[pane] == lower { origins?[pane] = upper }
            }
            lowerDocks?[upper] = nil
            stackPercents?[upper] = nil
        }
        if lowerDocks?.isEmpty == true { lowerDocks = nil }
        if stackPercents?.isEmpty == true { stackPercents = nil }
    }

    /// Create a vertical split only on an explicit layout command. A stack
    /// shares its column's width and never steals space from adjacent bays.
    @discardableResult
    mutating func stack(_ pane: EditorPane, below upper: PanelDock) -> PanelDock? {
        guard columns.contains(upper), lowerDocks?[upper] == nil,
              groups[upper] != [pane] else { return nil }
        var copy = self
        if let source = copy.dock(of: pane) {
            copy.groups[source]?.removeAll { $0 == pane }
        } else {
            copy.stackingOrder = copy.windows.filter { $0 != pane }
            copy.forgetStack(pane)
        }
        copy.removeEmptyStacks()
        guard let lower = PanelDock.slots.first(where: { copy.active($0) == nil }) else { return nil }
        if copy.lowerDocks == nil { copy.lowerDocks = [:] }
        copy.lowerDocks?[upper] = lower
        copy.groups[lower] = [pane]
        copy.selected[lower] = pane
        self = copy
        return lower
    }

    // The boundary belongs to the layout before the drag. Removing a singleton
    // column to its left shifts that boundary back one place.
    mutating func insertColumn(_ pane: EditorPane, at boundary: Int) -> PanelDock? {
        let old = columns
        guard let source = dock(of: pane), (0...old.count).contains(boundary) else { return nil }
        var index = boundary
        if let position = old.firstIndex(of: source), groups[source] == [pane], lowerDocks?[source] == nil {
            guard boundary != position && boundary != position + 1 else { return nil }
            if position < boundary { index -= 1 }
        }
        // Keep the remaining half in place when a tab leaves a two-storey column.
        let remaining = old.map { top in
            column(top).filter { $0 != source || groups[source] != [pane] }
        }.filter { !$0.isEmpty }
        let slots: [PanelDock]
        switch remaining.count {
        case 0: slots = [.centre]
        case 1: slots = [.left, .right]
        case 2: slots = [.left, .centre, .right]
        case 3: slots = [.left, .innerLeft, .centre, .right]
        default: slots = PanelDock.columns
        }
        guard remaining.count < PanelDock.columns.count, slots.indices.contains(index),
              remaining.flatMap({ $0 }).count < PanelDock.slots.count else {
            return nil
        }
        let previous = self
        groups[source]?.removeAll { $0 == pane }
        for dock in PanelDock.slots {
            groups[dock] = nil
            selected[dock] = nil
        }
        lowerDocks = nil
        stackPercents = nil
        let target = slots[index]
        groups[target] = [pane]
        selected[target] = pane
        var spare = PanelDock.slots.filter { !slots.contains($0) }.makeIterator()
        for (stack, top) in zip(remaining, slots.filter({ $0 != target })) {
            var destinations = [top]
            if stack.count == 2, let lower = spare.next() {
                destinations.append(lower)
                if lowerDocks == nil { lowerDocks = [:] }
                lowerDocks?[top] = lower
                if let value = previous.stackPercents?[stack[0]] { setStackPercent(value, for: top) }
            }
            for (from, to) in zip(stack, destinations) {
                groups[to] = previous.groups[from]?.filter { $0 != pane }
                selected[to] = previous.active(from) == pane ? groups[to]?.first : previous.active(from)
                for window in previous.windows where previous.origins?[window] == from {
                    origins?[window] = to
                }
            }
        }
        return target
    }

    mutating func float(_ pane: EditorPane) {
        guard let source = dock(of: pane) else { reveal(pane); return }
        if groups[source] == [pane], let pair = lowerDocks?.first(where: { $0.key == source || $0.value == source }) {
            let first = source == pair.key
            let other = first ? pair.value : pair.key
            if stackReturns == nil { stackReturns = [:] }
            stackReturns?[pane] = StackReturn(upper: pair.key, lower: pair.value, first: first,
                                              otherTabs: groups[other] ?? [], percent: stackPercents?[pair.key])
        }
        if origins == nil { origins = [:] }
        origins?[pane] = source
        stackingOrder = windows + [pane]
        groups[source]?.removeAll { $0 == pane }
        removeEmptyStacks()
    }

    private mutating func forgetStack(_ pane: EditorPane) {
        stackReturns?[pane] = nil
        if stackReturns?.isEmpty == true { stackReturns = nil }
    }

    mutating func dock(_ pane: EditorPane) {
        guard dock(of: pane) == nil else { return }
        guard let saved = stackReturns?[pane],
              let upper = saved.otherTabs.compactMap({ dock(of: $0) }).first else {
            move(pane, to: origins?[pane] ?? returnDock ?? .right)
            return
        }

        // Inserting a column renumbers the slots. Follow the other half of
        // this stack, never the old address (which might now hold Program).
        // If a replacement occupied the split or we ran out of slots,
        // rejoin the sibling as a tab without hiding the replacement.
        let slots = [saved.lower] + PanelDock.slots
        guard columns.contains(upper), lowerDocks?[upper] == nil,
              groups[upper] == saved.otherTabs,
              let lower = slots.first(where: { PanelDock.slots.contains($0) && active($0) == nil }) else {
            move(pane, to: upper)
            return
        }
        if saved.first {
            groups[lower] = groups[upper]
            selected[lower] = selected[upper]
        }
        let target = saved.first ? upper : lower
        groups[target] = [pane]
        selected[target] = pane
        stackingOrder = windows.filter { $0 != pane }
        if lowerDocks == nil { lowerDocks = [:] }
        lowerDocks?[upper] = lower
        if let value = saved.percent { setStackPercent(value, for: upper) }
        forgetStack(pane)
    }

    mutating func place(_ pane: EditorPane, frame: CGRect) {
        if frames == nil { frames = [:] }
        frames?[pane] = frame
        reveal(pane)
    }

    /// The dock binding is shared across windows. A later move, resize or
    /// dock must win over the end of a gesture that started on an old frame.
    mutating func place(_ pane: EditorPane, frame: CGRect, from start: FloatingPlacement, in area: CGSize) {
        guard windows.contains(pane), floatingPlacement(for: pane, in: area) == start else { return }
        // A temporary Stage Manager constraint is not a user resize.
        // Keep the saved vertical geometry on a purely horizontal edit
        // (and vice versa), but anchor any resized axis at its visible edge.
        var saved = frame
        if let original = start.savedFrame {
            if frame.minX == start.frame.minX && frame.width == start.frame.width {
                saved.origin.x = original.origin.x
                saved.size.width = original.size.width
            }
            if frame.minY == start.frame.minY && frame.height == start.frame.height {
                saved.origin.y = original.origin.y
                saved.size.height = original.size.height
            }
        }
        place(pane, frame: saved)
    }

    func frame(for pane: EditorPane, in area: CGSize, move: CGSize = .zero, resize: CGSize = .zero) -> CGRect {
        floatingPlacement(for: pane, in: area).target(move: move, resize: resize)
    }

    func floatingPlacement(for pane: EditorPane, in area: CGSize) -> FloatingPlacement {
        let saved = frames?[pane] ?? (pane == .controls ? floatingFrame : nil)
        let wide = pane == .program || pane == .sequence
        let minWidth = min(area.width, wide ? 360 : 260)
        let minHeight = min(area.height, pane == .sequence ? 300 : 220)
        let width = min(area.width, max(minWidth, saved?.width ?? (wide ? area.width * 0.62 : 320)))
        let height = min(area.height, max(minHeight, saved?.height ?? (wide ? area.height * 0.48 : 460)))
        let left = pane == .project || pane == .effects
        let offset: CGFloat = pane == .effects ? 52 : 12
        let startX = left ? offset : (wide ? (area.width - width) / 2 : area.width - width - offset)
        let startY = pane == .sequence ? area.height - height - offset : offset
        // Clamp the saved rectangle before applying deltas, so a smaller window responds immediately.
        let x = min(area.width - width, max(0, (saved?.minX ?? startX)))
        let y = min(area.height - height, max(0, (saved?.minY ?? startY)))
        return FloatingPlacement(frame: CGRect(x: x, y: y, width: width, height: height),
                                 minimum: CGSize(width: minWidth, height: minHeight), area: area, savedFrame: saved)
    }
}

/// The starting rectangle and its limits stay fixed during a drag. No lookup of
/// the saved window or recalculation of the default placement on each pointer event.
struct FloatingPlacement: Equatable {
    let frame: CGRect
    let minimum: CGSize
    let area: CGSize
    // Different windows can clamp distinct saved rectangles to one visible
    // frame. Include the original in the stale-gesture equality check.
    let savedFrame: CGRect?

    func target(move: CGSize, resize: CGSize) -> CGRect {
        let x = frame.origin.x, y = frame.origin.y
        return CGRect(x: min(area.width - frame.width, max(0, x + move.width)),
                      y: min(area.height - frame.height, max(0, y + move.height)),
                      width: min(area.width - x, max(minimum.width, frame.width + resize.width)),
                      height: min(area.height - y, max(minimum.height, frame.height + resize.height)))
    }

    func preview(resizing: Bool, delta: CGSize) -> FloatingPreview {
        let target = target(move: resizing ? .zero : delta, resize: resizing ? delta : .zero)
        return FloatingPreview(frame: target, resizing: resizing)
    }
}

struct FloatingPreview: Equatable {
    let frame: CGRect
    let resizing: Bool
}

/// Decode once per saved layout, including failed reads. Empty data means the user
/// chose the standard panels and can still opt into a separate Controls column.
final class SavedPanelReader {
    struct Snapshot {
        let custom: PanelArrangement?
        let corrupt: Bool

        func landscapeSplit(requested: Bool) -> Bool { requested && !corrupt }
    }

    private var previous = Data()
    private var snapshot = Snapshot(custom: nil, corrupt: false)

    func read(_ data: Data) -> Snapshot {
        guard data != previous else { return snapshot }
        previous = data
        let panels = data.isEmpty ? nil : try? JSONDecoder().decode(PanelArrangement.self, from: data)
        let valid = panels.flatMap { $0.containsEachPanelOnce ? $0 : nil }
        snapshot = Snapshot(custom: valid, corrupt: !data.isEmpty && valid == nil)
        return snapshot
    }
}

extension PanelArrangement {
    var containsEachPanelOnce: Bool {
        if let pairs = lowerDocks {
            let slots = Array(pairs.keys) + Array(pairs.values)
            guard Set(slots).count == slots.count, !pairs.keys.contains(.lower),
                  slots.allSatisfy({ PanelDock.slots.contains($0) && active($0) != nil }) else { return false }
        }
        if let stackPercents, stackPercents.contains(where: {
            lowerDocks?[$0.key] == nil || !(30...70).contains($0.value)
        }) { return false }
        // Before stackingOrder, only Effect Controls could be absent from the docks.
        if stackingOrder == nil && windows.contains(where: { $0 != .controls }) { return false }
        if active(.lower) != nil && lowerDocks?.values.contains(.lower) != true { return false }
        let panes = groups.values.flatMap { $0 } + windows
        let unique = Set(panes)
        return unique.count == panes.count && unique.isSuperset(of: EditorPane.required)
    }
}
