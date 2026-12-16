import Foundation

/// On overflow, anchor Play and Undo at opposite ends. Keep Start and Redo there too
/// if the centre still has room for the marker pair, camera switch, clock and Marks.
struct TransportLayout {
    let width: CGFloat
    let markers: Bool
    let multicam: Bool

    // Both sides get the same space so optional commands never offset Play.
    var fitsNavigation: Bool {
        let left: CGFloat = 92 + 44 + (multicam ? 44 : 0)
        let right: CGFloat = 88 + (markers ? 88 : 0)
        return width >= 7 * 44 + 2 * (max(left, right) + 16)
    }

    var pinPairs: Bool {
        let extras = (markers ? 2 : 0) + (multicam ? 1 : 0)
        return width >= CGFloat(4 + extras) * 44 + 120
    }
}
