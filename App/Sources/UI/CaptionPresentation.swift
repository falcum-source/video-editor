import Foundation

enum CaptionPresentation {
    static let width: CGFloat = 360

    /// Compact iPad windows can still fit the regular caption popover. Base
    /// this on width only so opening the language keyboard cannot change host.
    static func prefersPopover(width available: CGFloat, pad: Bool) -> Bool {
        pad && available >= width + 2 * 16
    }
}
