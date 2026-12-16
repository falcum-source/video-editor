import Foundation

enum EditorPane: String, Codable, CaseIterable {
    case project = "Project", effects = "Effects", controls = "Effect Controls"
    case program = "Program", sequence = "Sequence"
}

enum PanelDock: String, Codable, CaseIterable {
    case left = "Left", innerLeft = "Inner left", centre = "Centre", innerRight = "Inner right", right = "Right"
    case middle = "Middle row", bottom = "Bottom"

    static let columns: [PanelDock] = [.left, .innerLeft, .centre, .innerRight, .right]
}

struct PanelArrangement: Codable, Equatable {
    private(set) var groups: [PanelDock: [EditorPane]] = [
        .left: [.project, .effects], .centre: [.program], .right: [.controls], .bottom: [.sequence]
    ]
    private var selected: [PanelDock: EditorPane] = [:]
    private var stackingOrder: [EditorPane]?
    private var origins: [EditorPane: PanelDock]?
    private var frames: [EditorPane: CGRect]?

    // Keep layouts saved when only Effect Controls could float.
    private var returnDock: PanelDock?
    private var floatingFrame: CGRect?

    var windows: [EditorPane] {
        stackingOrder ?? EditorPane.allCases.filter { dock(of: $0) == nil }
    }

    var floating: Bool { dock(of: .controls) == nil }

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

    mutating func move(_ pane: EditorPane, to target: PanelDock, swap: Bool = false) {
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
            }
            groups[target, default: []].append(pane)
        }
        reveal(pane)
    }

    var columns: [PanelDock] { PanelDock.columns.filter { active($0) != nil } }

    // The boundary belongs to the layout before the drag. Removing a singleton
    // column to its left shifts that boundary back one place.
    mutating func insertColumn(_ pane: EditorPane, at boundary: Int) -> PanelDock? {
        let old = columns
        guard let source = dock(of: pane), (0...old.count).contains(boundary) else { return nil }
        var index = boundary
        if let position = old.firstIndex(of: source), groups[source] == [pane] {
            guard boundary != position && boundary != position + 1 else { return nil }
            if position < boundary { index -= 1 }
        }
        groups[source]?.removeAll { $0 == pane }
        let remaining = columns
        let slots: [PanelDock]
        switch remaining.count {
        case 0: slots = [.centre]
        case 1: slots = [.left, .right]
        case 2: slots = [.left, .centre, .right]
        case 3: slots = [.left, .innerLeft, .centre, .right]
        default: slots = PanelDock.columns
        }
        let previous = self
        for dock in old {
            groups[dock] = nil
            selected[dock] = nil
        }
        let target = slots[index]
        groups[target] = [pane]
        selected[target] = pane
        for (from, to) in zip(remaining, slots.filter({ $0 != target })) {
            groups[to] = previous.groups[from]
            selected[to] = previous.active(from)
            for window in previous.windows where previous.origins?[window] == from {
                origins?[window] = to
            }
        }
        return target
    }

    mutating func float(_ pane: EditorPane) {
        guard let source = dock(of: pane) else { reveal(pane); return }
        if origins == nil { origins = [:] }
        origins?[pane] = source
        stackingOrder = windows + [pane]
        groups[source]?.removeAll { $0 == pane }
    }

    mutating func dock(_ pane: EditorPane) {
        guard dock(of: pane) == nil else { return }
        move(pane, to: origins?[pane] ?? returnDock ?? .right)
    }

    mutating func place(_ pane: EditorPane, frame: CGRect) {
        if frames == nil { frames = [:] }
        frames?[pane] = frame
        reveal(pane)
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
                                 minimum: CGSize(width: minWidth, height: minHeight), area: area)
    }
}

/// The starting rectangle and its limits stay fixed during a drag. No lookup of
/// the saved window or recalculation of the default placement on each pointer event.
struct FloatingPlacement {
    let frame: CGRect
    let minimum: CGSize
    let area: CGSize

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

private extension PanelArrangement {
    var containsEachPanelOnce: Bool {
        // Before stackingOrder, only Effect Controls could be absent from the docks.
        if stackingOrder == nil && windows.contains(where: { $0 != .controls }) { return false }
        let panes = groups.values.flatMap { $0 } + windows
        return panes.count == EditorPane.allCases.count && Set(panes) == Set(EditorPane.allCases)
    }
}
