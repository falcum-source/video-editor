import Foundation

/// On overflow, anchor Play and Undo at opposite ends. Keep Start and Redo there too
/// if the centre still has room for the marker pair, camera switch, clock and Marks.
struct TransportLayout {
    let width: CGFloat
    let markers: Bool
    let multicam: Bool

    enum Navigation: Int {
        case compact = 0, bounds = 3, frames = 5, edits = 7

        var showsSteps: Bool { self == .frames || self == .edits }
    }

    // At 375 pt, seven 44 pt controls leave 63 pt for the clock and a 4 pt inset.
    // Keep marker jumps, camera switching and history ahead of extra frame buttons.
    var phoneStepClockWidth: CGFloat? {
        let buttons = 7 + (markers ? 2 : 0) + (multicam ? 1 : 0)
        let room = width - CGFloat(buttons) * 44 - 4
        return room >= 63 ? min(100, room) : nil
    }

    // Both sides get the same space so optional commands never offset Play.
    // Keep the full 44 pt targets and drop edit jumps before frame steps.
    var navigation: Navigation {
        let left: CGFloat = multicam ? 180 : 136   // 92 pt clock, Marks, cameras
        let right: CGFloat = markers ? 176 : 88   // history, marker jumps
        let side = max(left, right) + 16
        let available = width - 2 * side
        if available >= 308 { return .edits }
        if available >= 220 { return .frames }
        if available >= 132 { return .bounds }
        return .compact
    }

    // Only widen the clock after all seven navigation buttons fit.
    // The history side (at most four buttons) is always the smaller one.
    var fitsInlineClock: Bool {
        let side = (width - 308) / 2
        let controls: CGFloat = multicam ? 88 : 44
        return side >= 200 + controls + 16
    }

    // The clock needs more room than a single button. At 280 pt, putting
    // marker and camera controls before it leaves just 16 pt in the viewport.
    func clockFirst(largeText: Bool) -> Bool {
        guard markers || multicam else { return false }
        let reserved: CGFloat = pinPairs ? 176 : 132 // Also count Start inside the strip.
        let optional: CGFloat = (markers ? 88 : 0) + (multicam ? 44 : 0)
        return largeText || width - reserved - optional < 92
    }

    // A landscape iPhone can give Program only 280 pt. Keep both ends
    // fixed there and leave 60 pt for the clock beside the 44 pt Marks button.
    private var clockRoom: CGFloat {
        let buttons = 5 + (markers ? 2 : 0) + (multicam ? 1 : 0)
        return width - CGFloat(buttons) * 44
    }

    var pinPairs: Bool { clockRoom >= 60 }

    var compactClockWidth: CGFloat? {
        pinPairs && clockRoom < 92 ? clockRoom : nil
    }
}
