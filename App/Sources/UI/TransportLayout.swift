import Foundation

/// On overflow, anchor Play and Undo at opposite ends. Keep Start and Redo there too
/// if the centre still has room for the marker pair, camera switch, clock and Marks.
struct TransportLayout {
    let width: CGFloat
    let markers: Bool
    let multicam: Bool

    var pinPairs: Bool {
        let extras = (markers ? 2 : 0) + (multicam ? 1 : 0)
        return width >= CGFloat(4 + extras) * 44 + 120
    }
}
