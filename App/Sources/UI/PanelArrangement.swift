import Foundation

enum EditorPane: String, Codable, CaseIterable {
    case project = "Project", effects = "Effects", controls = "Effect Controls"
    case program = "Program", sequence = "Sequence"
}

enum PanelDock: String, Codable, CaseIterable {
    case left = "Left", centre = "Centre", right = "Right", bottom = "Bottom"
}

struct PanelArrangement: Codable {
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
        return CGRect(x: min(area.width - width, max(0, x + move.width)),
                      y: min(area.height - height, max(0, y + move.height)),
                      width: min(area.width - x, max(minWidth, width + resize.width)),
                      height: min(area.height - y, max(minHeight, height + resize.height)))
    }
}
