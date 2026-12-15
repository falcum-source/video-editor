import Foundation

enum EditorPane: String, Codable, CaseIterable {
    case project = "Project", effects = "Effects", controls = "Effect Controls"
    case program = "Program", sequence = "Sequence"

    var transfer: String { "editor-pane-" + rawValue }

    static func dragged(_ items: [String]) -> Self? {
        guard items.count == 1, let value = items.first else { return nil }
        switch value {
        case "browser": return .project
        case "monitor": return .program
        case "sequence": return .sequence
        default: return allCases.first { $0.transfer == value }
        }
    }
}

enum PanelDock: String, Codable, CaseIterable {
    case left = "Left", centre = "Centre", right = "Right", bottom = "Bottom"
}

struct PanelArrangement: Codable {
    private(set) var groups: [PanelDock: [EditorPane]] = [
        .left: [.project, .effects], .centre: [.program], .right: [.controls], .bottom: [.sequence]
    ]
    private var selected: [PanelDock: EditorPane] = [:]
    private var returnDock: PanelDock = .right
    var floatingFrame: CGRect?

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
        if let dock = dock(of: pane) { selected[dock] = pane }
    }

    mutating func move(_ pane: EditorPane, to target: PanelDock, swap: Bool = false) {
        let source = dock(of: pane)
        if source != target {
            groups[source ?? returnDock]?.removeAll { $0 == pane }
            if swap, let source, let other = active(target) {
                groups[target]?.removeAll { $0 == other }
                groups[source, default: []].append(other)
                selected[source] = other
            }
            groups[target, default: []].append(pane)
        }
        reveal(pane)
    }

    mutating func floatControls() {
        guard let source = dock(of: .controls) else { return }
        returnDock = source
        groups[source]?.removeAll { $0 == .controls }
    }

    mutating func dockControls() { move(.controls, to: returnDock) }

    func frame(in area: CGSize, move: CGSize = .zero, resize: CGSize = .zero) -> CGRect {
        let width = min(area.width, max(240, (floatingFrame?.width ?? 320) + resize.width))
        let height = min(area.height, max(200, (floatingFrame?.height ?? 460) + resize.height))
        let x = (floatingFrame?.minX ?? area.width - 332) + move.width
        let y = (floatingFrame?.minY ?? 12) + move.height
        return CGRect(x: max(0, min(area.width - width, x)), y: max(0, min(area.height - height, y)),
                      width: width, height: height)
    }
}
