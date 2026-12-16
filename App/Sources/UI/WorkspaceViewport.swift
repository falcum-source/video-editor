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

    func scrollsSequence(in layout: PanelLayout) -> Bool {
        layout.sequenceFrame(sideBySide: self == .phoneColumns).height < PanelLayout.contentHeight(.sequence)
    }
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
}
