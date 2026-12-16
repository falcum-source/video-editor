import Foundation

enum ProgramComparisonMode: String, CaseIterable {
    case split = "Split"
    case sideBySide = "Side by side"
}

/// Program stays at its fitted playback resolution. Side by side fits
/// two copies inside the existing room, even for a tall sequence.
struct ProgramComparisonLayout: Equatable {
    let before: CGRect
    let after: CGRect
    let mode: ProgramComparisonMode
    let scale: CGFloat
    let offset: CGSize

    init(frame: ProgramFraming, mode: ProgramComparisonMode) {
        self.mode = mode
        let room = frame.room
        if mode == .sideBySide, frame.fit.width > 0, room.width > 4 {
            let column = (room.width - 4) / 2
            let shrink = min(1, column / frame.fit.width)
            let size = CGSize(width: frame.fit.width * shrink, height: frame.fit.height * shrink)
            let first = CGRect(x: (column - size.width) / 2, y: (room.height - size.height) / 2,
                               width: size.width, height: size.height)
            before = first
            after = first.offsetBy(dx: column + 4, dy: 0)
            scale = shrink
            offset = CGSize(width: (column + 4) / 2, height: 0)
        } else {
            before = frame.picture
            after = frame.picture
            scale = frame.scale
            offset = frame.offset
        }
    }

    var canDrag: Bool { mode == .split && before.width >= 44 && before.height >= 44 }

    func fraction(at x: CGFloat) -> CGFloat {
        guard before.width > 0, x.isFinite else { return 0.5 }
        return min(0.98, max(0.02, (x - before.minX) / before.width))
    }

    func divider(at share: CGFloat) -> CGFloat {
        before.minX + before.width * min(0.98, max(0.02, share.isFinite ? share : 0.5))
    }

    /// Only the touch area is clamped. The divider itself can reach both edges.
    func gripCentre(at share: CGFloat) -> CGFloat {
        guard canDrag else { return before.midX }
        return min(before.maxX - 22, max(before.minX + 22, divider(at: share)))
    }
}
