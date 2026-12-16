import Foundation

/// The sheet's usable area after padding and safe areas. The readout must not
/// resize the plot when selecting a key or clearing temporary paste feedback:
/// a change to the axes' size cancels an active drag.
struct KeyframeSheetLayout {
    let size: CGSize
    let lineHeight: CGFloat
    let largeText: Bool

    var combined: Bool { size.width >= 460 && size.height < 348 }
    var iconModes: Bool { largeText || size.width < 244 || (combined && size.width < 504) }
    var modeWidth: CGFloat { iconModes ? 44 : 56 }
    var toolWidth: CGFloat { combined ? 236 : max(size.width, 220) }
    var readoutHeight: CGFloat { max(22, lineHeight.rounded(.up)) }
    var titleWidth: CGFloat { size.width - 44 - modeWidth * 2 - 8 - (combined ? toolWidth + 4 : 0) }

    // A pinned header and a 4 pt gap. Keep all controls at 44 pt even
    // when a small window needs a scrolling body below that header.
    var bodyHeight: CGFloat { max(0, size.height - 48) }
    var chrome: CGFloat { (combined ? 0 : 48) + readoutHeight + 8 + 44 }
    var plotHeight: CGFloat { max(100, bodyHeight - chrome) }
    var scrolls: Bool { bodyHeight < chrome + 100 }
}
