import EditorCore
import Foundation

/// Unlike an insertion, an effect needs the clip actually under the pointer.
/// Neither the ruler, row gutters nor the clamped time before zero are clips.
struct TimelineEffectTarget: Equatable {
    let clip: UUID
    let track: UUID
    let outline: CGRect

    init?(point: CGPoint, viewport: CGRect, offset: CGPoint, rowHeight: CGFloat,
          rows: [Track], scale: TimelineScale) {
        guard viewport.contains(point), rowHeight > 4 else { return nil }
        let row = Int(floor((offset.y + point.y - viewport.minY) / rowHeight))
        guard rows.indices.contains(row), rows[row].kind == .video, !rows[row].locked, !rows[row].hidden else { return nil }
        // Don't round to a frame. At high zoom that would switch clips up to
        // half a frame before the cut, even though the old picture is visible.
        let x = offset.x + (point.x - viewport.midX)
        guard x.isFinite, x >= 0, let hit = scale.visible(rows[row].clips, in: x..<x.nextUp).first else { return nil }
        let left = scale.x(hit.start)
        let frame = CGRect(x: viewport.midX + (left - offset.x),
                           y: viewport.minY + CGFloat(row) * rowHeight - offset.y + 2,
                           width: max(1, scale.x(hit.end) - left), height: rowHeight - 4)
        guard frame.contains(point) else { return nil }
        clip = hit.id
        track = rows[row].id
        outline = frame.intersection(viewport)
    }

    func accepts(_ project: Project) -> Bool {
        guard let at = project.locate(clip) else { return false }
        let row = project.tracks[at.track]
        return row.id == track && !row.locked && !row.hidden && row.kind == .video
    }
}

/// Snapshot only at drag start / release, never during pointer updates. A drop
/// may target a different clip to the one selected when lifting a tile.
struct EffectDragSnapshot {
    let project: Project
    let path: [UUID]
    let selection: UUID?
    var chosen: Set<UUID> = []

    func matches(_ current: Project, path active: [UUID], selection selected: UUID?, chosen currentIDs: Set<UUID> = []) -> Bool {
        selection == selected && chosen == currentIDs && path == active && project == current
    }

    private static let prefix = "com.destinovacall.editor.effect."
    static func isEffectType(_ type: String) -> Bool { type.hasPrefix(prefix) }

    static func type(session: UUID, selection: UUID?) -> String {
        prefix + session.uuidString.lowercased() + "." + (selection?.uuidString.lowercased() ?? "unselected")
    }
}
