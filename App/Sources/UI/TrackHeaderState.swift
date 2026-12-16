import EditorCore
import Foundation

/// A SceneStorage preference survives a temporary switch to a narrow window.
enum TrackHeaderMode {
    case compact, collapsed, expanded

    init(width: CGFloat, pad: Bool, direct: Bool) {
        if pad && width >= 1024 { self = direct ? .expanded : .collapsed }
        else { self = .compact }
    }

    func gutter(width: CGFloat) -> CGFloat {
        self == .expanded ? 176 : TrackStripLayout.gutter(width: width)
    }
}

/// Store only the inputs to each row's menu and controls. The actions look up
/// the live track by ID, so ordinary clip edits can reuse those UIKit views.
struct TrackHeaderState: Equatable {
    let id: UUID
    let name: String
    let kind: TrackKind
    let muted, hidden, locked, syncLocked: Bool
    let closeGaps, moveUp, moveDown: Bool

    init(_ rows: [Track], at index: Int) {
        let track = rows[index]
        id = track.id
        name = track.name
        kind = track.kind
        muted = track.muted
        hidden = track.hidden
        locked = track.locked
        syncLocked = track.syncLocked
        closeGaps = !track.locked && track.timelineGapCount > 0
        moveUp = index > 0 && rows[index - 1].kind == track.kind
        moveDown = index + 1 < rows.count && rows[index + 1].kind == track.kind
    }
}

/// Track and Sync retain their full 44-point hits on the narrowest phone.
struct TrackStripLayout {
    static func gutter(width: CGFloat) -> CGFloat { width < 460 ? 88 : 94 }

    let badge: CGRect
    let icons: [CGRect]

    init(size: CGSize, badge: Bool, count: Int) {
        let width = min(size.width - 6, badge ? 34 : size.width)
        self.badge = CGRect(x: floor((size.width - width) / 2), y: size.height / 2 + 1, width: width, height: 22)
        let side = min(19, floor((size.width - 4) / CGFloat(count)) - 1)
        let left = floor((size.width - CGFloat(count) * (side + 1) + 1) / 2)
        icons = (0..<count).map { index in
            CGRect(x: left + CGFloat(index) * (side + 1), y: floor(size.height / 2 - 12 - side / 2),
                   width: side, height: side)
        }
    }
}
