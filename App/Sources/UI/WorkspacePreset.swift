import Foundation

enum WorkspaceSelection: String, Codable {
    case project = "Project", timeline = "Timeline", effects = "Effects", controls = "Effect Controls"

    var pane: EditorPane {
        switch self {
        case .project: .project
        case .timeline: .sequence
        case .effects: .effects
        case .controls: .controls
        }
    }

    // When a dedicated inspector replaces the Controls tab, Effects stands
    // for both panels. Otherwise only the tab the user chose is selected.
    func isSelected(for current: Self, separateInspector: Bool) -> Bool {
        switch current {
        case .project, .timeline: self == .project || self == .timeline
        case .effects: self == .effects
        case .controls: self == (separateInspector ? .effects : .controls)
        }
    }

    static func restored(_ raw: String?, from panels: SavedPanelReader.Snapshot) -> Self {
        guard !panels.corrupt, let raw else { return .project }
        return Self(rawValue: raw) ?? .project
    }
}

struct WorkspaceConfiguration: Codable, Equatable {
    var panels: PanelArrangement?
    var tab = WorkspaceSelection.project
    var separate = false
    var timelineFirst = false
    var browserRight = false
    var monitorPercent = 50
    var browserPercent = 42

    // Individual defaults are read independently from the dock data. A bad
    // preference should affect only its own divider, even before first layout.
    private static let monitorRange = 40...60
    private static let browserRange = 36...48

    static func restoredMonitor(_ value: Int) -> Int {
        monitorRange.contains(value) ? value : Self().monitorPercent
    }

    static func restoredBrowser(_ value: Int) -> Int {
        browserRange.contains(value) ? value : Self().browserPercent
    }

    var isValid: Bool {
        Self.monitorRange.contains(monitorPercent) && Self.browserRange.contains(browserPercent)
            && (panels?.containsEachPanelOnce ?? true)
    }

    /// Build the same set of tabs for the chooser thumbnails, drag previews
    /// and the first move out of the standard workspace.
    func arrangement(separate: Bool) -> PanelArrangement {
        if let panels { return panels }
        var result = PanelArrangement()
        let browser: PanelDock = browserRight ? .right : .left
        if browserRight {
            result.move(.controls, to: .left)
            result.move(.project, to: .right)
            result.move(.effects, to: .right)
        }
        if !separate { result.move(.controls, to: browser) }
        if tab == .controls && !separate { result.reveal(.controls) }
        else { result.reveal(tab == .effects || tab == .controls ? .effects : .project) }
        return result
    }

    struct Tile {
        let pane: EditorPane
        let rect: CGRect
        let floating: Bool
    }

    func tiles(in area: CGSize) -> [Tile] {
        let fraction = CGFloat(browserPercent) / 168
        let layout = PanelLayout(size: area, rowFraction: CGFloat(monitorPercent) / 100,
                                 sideFraction: fraction, timelineFirst: timelineFirst)
        let side = separate ? PanelSplit.sideWidth(area, fraction: fraction)
                            : area.width * CGFloat(browserPercent) / 100
        let docks = arrangement(separate: separate)
        let rects = layout.frames(docks, standardWidth: panels == nil ? side : nil)
        let fixed: [Tile] = PanelDock.allCases.compactMap { dock in
            guard let pane = docks.active(dock), let rect = rects[dock] else { return nil }
            return Tile(pane: pane, rect: rect, floating: false)
        }
        return fixed + docks.windows.map { Tile(pane: $0, rect: docks.frame(for: $0, in: area), floating: true) }
    }
}

enum WorkspacePreset: String, CaseIterable {
    case editing = "Editing", studio = "Studio", wide = "Studio Wide"
    case effects = "Effects", review = "Review"

    var caption: String {
        switch self {
        case .editing: "Browser tabs beside Program"
        case .studio: "Project above Effects, controls beside them"
        case .wide: "Source beside controls, colour, mixer and text on the right"
        case .effects: "Effects and controls on opposite sides"
        case .review: "Full-width picture with tools below"
        }
    }

    var layout: WorkspaceConfiguration {
        switch self {
        case .editing: return WorkspaceConfiguration()
        case .studio:
            var panels = PanelArrangement()
            panels.move(.controls, to: .innerLeft)
            panels.stack(.effects, below: .left)
            return WorkspaceConfiguration(panels: panels, monitorPercent: 58, browserPercent: 40)
        case .wide:
            var panels = PanelArrangement()
            panels.move(.controls, to: .innerLeft)
            panels.move(.source, to: .innerLeft)
            panels.reveal(.controls)
            panels.stack(.effects, below: .left)
            panels.move(.colour, to: .right)
            panels.move(.mixer, to: .right)
            panels.reveal(.colour)
            if let lower = panels.stack(.captions, below: .right) {
                panels.move(.transcript, to: lower)
                panels.reveal(.captions)
                panels.setStackPercent(58, for: .right)
            }
            return WorkspaceConfiguration(panels: panels, monitorPercent: 60, browserPercent: 40)
        case .effects:
            return WorkspaceConfiguration(tab: .effects, separate: true, monitorPercent: 56, browserPercent: 40)
        case .review:
            var panels = PanelArrangement()
            for pane in [EditorPane.project, .effects, .controls] { panels.move(pane, to: .bottom) }
            panels.reveal(.sequence)
            return WorkspaceConfiguration(panels: panels, tab: .timeline, monitorPercent: 60)
        }
    }
}

struct NamedWorkspace: Codable, Identifiable, Equatable {
    let id: UUID
    let name: String
    let layout: WorkspaceConfiguration
}

/// Local workspace preferences never become part of the project or its undo history.
struct WorkspaceCollection: Equatable {
    private(set) var entries: [NamedWorkspace] = []

    enum Problem: String, Error {
        case empty = "Enter a workspace name."
        case tooLong = "Use up to 40 characters."
        case duplicate = "That name is already in use."
        case changed = "This workspace changed in another window. Open it again."
        case invalid = "Couldn’t read this layout. Restore the editor layout and try again."
    }

    init() {}

    init?(data: Data) {
        if data.isEmpty { return }
        guard let decoded = try? JSONDecoder().decode([NamedWorkspace].self, from: data),
              Set(decoded.map(\.id)).count == decoded.count,
              decoded.allSatisfy({ $0.layout.isValid }) else { return nil }
        entries = decoded
    }

    func data() throws -> Data { try JSONEncoder().encode(entries) }

    mutating func save(_ layout: WorkspaceConfiguration, name: String, replacing old: NamedWorkspace? = nil) throws {
        guard layout.isValid else { throw Problem.invalid }
        let title = name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !title.isEmpty else { throw Problem.empty }
        guard title.count <= 40, title.utf8.count <= 512 else { throw Problem.tooLong }
        if let old, !entries.contains(old) { throw Problem.changed }
        let names = entries.filter { $0.id != old?.id }.map(\.name) + WorkspacePreset.allCases.map(\.rawValue)
        guard !names.contains(where: { $0.caseInsensitiveCompare(title) == .orderedSame }) else {
            throw Problem.duplicate
        }
        if let old { try remove(old) }
        entries.insert(NamedWorkspace(id: old?.id ?? UUID(), name: title, layout: layout), at: 0)
    }

    mutating func remove(_ entry: NamedWorkspace) throws {
        guard let index = entries.firstIndex(of: entry) else { throw Problem.changed }
        entries.remove(at: index)
    }
}
