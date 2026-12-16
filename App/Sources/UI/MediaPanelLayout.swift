import Foundation

/// Leave the two source buttons and the first row of results reachable at once.
/// The album or bin toolbar stays above its own results, including during selection.
struct MediaPanelLayout {
    let size: CGSize
    var rail: Bool { size.width >= 204 && size.height < 160 }
    // A single strip needs two source tabs, Paste, a separator and four
    // project controls. Keep the same slots when search or a bin opens.
    var projectInset: CGFloat {
        guard size.width >= 320 else { return 0 }
        return min(252, size.width - 180)
    }

    var contentHeight: CGFloat { max(size.height, rail ? 100 : 136) }
    var compactTiles: Bool { contentHeight - (rail ? 0 : 45) < 195 }
    var galleryMinimum: CGFloat {
        if rail { return 67 }
        // Two thumbnails with an exposed 44 pt drag target even at 141 pt.
        return size.width < 208 && compactTiles ? 60 : 96
    }
}

/// Keep both first-use actions above the fold in a two-deck Studio column.
struct MediaEntryLayout {
    let size: CGSize
    var inset: CGFloat { size.width < 280 ? 6 : 16 }
    var showsHeading: Bool { size.width >= 280 && size.height >= 156 }
    var spacing: CGFloat { showsHeading ? 10 : 2 }
    var buttonWidth: CGFloat { max(44, (min(392, size.width - inset * 2) - 6) / 2) }
}
