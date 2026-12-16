import Foundation

/// Decide orientation from the whole safe area, before reserving the Home bar.
/// A landscape iPad in a narrow window still uses vertically stacked panels.
enum WorkspaceViewport {
    case rows, phoneColumns, desktop

    init(size: CGSize, phone: Bool, pad: Bool, compactSearchWidth: CGFloat? = nil) {
        // The software keyboard can turn an upright iPad's usable area into a
        // landscape rectangle. Keep its active field mounted until the user
        // leaves search or changes the window width (resize or rotation).
        if compactSearchWidth == size.width { self = .rows; return }
        guard size.width > size.height else { self = .rows; return }
        if phone && size.width >= 565 { self = .phoneColumns }
        else if pad && size.width >= 720 { self = .desktop }
        else { self = .rows }
    }

    var orderTitle: String { self == .phoneColumns ? "Timeline on left" : "Timeline on top" }
}

extension PanelArrangement {
    /// Compact navigation can select Effects in a saved group that also
    /// contains Sequence. Reverse that choice without moving a floating pane.
    var revealingCompactTimeline: PanelArrangement {
        guard !isVisible(.sequence) else { return self }
        var next = self
        next.reveal(.sequence)
        return next
    }

    /// An explicit switch in the compact viewer also chooses its tab when
    /// the window widens. When grouped with Sequence the last choice wins.
    func revealingCompactViewer(browser: Bool) -> PanelArrangement {
        let viewer: EditorPane = browser ? .project : .program
        var next = revealingCompactTimeline
        if !next.isVisible(viewer) { next.reveal(viewer) }
        return next
    }
}

/// Keep tabs and panel actions above the scrollable tools. When there
/// isn't room for even one button below them, scroll the whole unit.
enum SequenceViewport: Equatable {
    case full, scrollBody, scrollAll

    static let header: CGFloat = 44
    static let minimumPinned: CGFloat = header + 56 // Full-height toolbar, including its vertical insets.

    init(height: CGFloat, joined: Bool = false, inspector: Bool = false) {
        let minimum = inspector ? Self.header + 44 : Self.minimumPinned
        if !joined && height < minimum { self = .scrollAll }
        else if inspector || height >= PanelLayout.contentHeight(.sequence) { self = .full }
        else { self = joined ? .scrollAll : .scrollBody }
    }
}
