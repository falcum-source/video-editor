import Foundation

/// The transcript has a native scrolling text view. Leave it room to scroll
/// and select words even if a short window needs to scroll the surrounding tools.
struct TranscriptPanelLayout {
    let viewport: CGSize
    let largeText: Bool

    var minimumReaderHeight: CGFloat {
        // On a short screen leave some space outside the text view for dragging the panel.
        min(184, max(96, (viewport.height * 0.6).rounded(.down)))
    }

    var stackSearch: Bool {
        // 132 pt search field, three 44 pt controls, 62 pt count and 8 pt gaps.
        largeText || viewport.width < 334
    }
}
