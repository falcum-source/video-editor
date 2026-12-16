import Foundation

/// Leave the two source buttons and the first row of results reachable at once.
/// The album or bin toolbar stays above its own results, including during selection.
struct MediaPanelLayout {
    let size: CGSize
    var rail: Bool { size.width >= 204 && size.height < 160 }
    var contentHeight: CGFloat { max(size.height, rail ? 100 : 160) }
    var compactTiles: Bool { contentHeight - (rail ? 0 : 45) < 195 }
    var galleryMinimum: CGFloat { rail ? 68 : 96 }
}
