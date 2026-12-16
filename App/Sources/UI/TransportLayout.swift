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

    // The clock needs more room than a single button. At 280 pt, putting
    // marker and camera controls before it leaves just 16 pt in the viewport.
    func clockFirst(largeText: Bool) -> Bool {
        guard markers || multicam else { return false }
        let reserved: CGFloat = pinPairs ? 176 : 132 // Also count Start inside the strip.
        let optional: CGFloat = (markers ? 88 : 0) + (multicam ? 44 : 0)
        return largeText || width - reserved - optional < 92
    }

    var pinPairs: Bool {
        let extras = (markers ? 2 : 0) + (multicam ? 1 : 0)
        return width >= CGFloat(4 + extras) * 44 + 120
    }
}
