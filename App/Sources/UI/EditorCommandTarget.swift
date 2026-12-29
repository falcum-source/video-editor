import EditorCore
import Foundation

enum EditorCommandScope {
    case sequence, inspector

    // The detached window shares the originating editor's history, but never
    // owns its timeline selection, paste destination or playback controls.
    func accepts(_ action: String) -> Bool {
        self == .sequence || action == "edit.undo" || action == "edit.redo"
    }
}

// Only take a snapshot for deferred commands, not during menu validation.
// Project's value storage is shared until edited. The same saved project can be
// open in two scenes, and two sequences can have the same (empty) selection.
struct EditorCommandTarget: Equatable {
    let editor: ObjectIdentifier
    let project: Project
    let path: [UUID]
    let primary: UUID?
    let selection: Set<UUID>

    /// Go to Time can stay open while a background scan fills in missing file dates and codecs.
    /// Keep exact equality for deferred edits and paste.
    func matchesForSeek(_ current: Self) -> Bool {
        guard editor == current.editor, path == current.path,
              primary == current.primary, selection == current.selection else { return false }
        if project == current.project { return true }

        // setDetails fills existing entries or appends a new one. Preserve all user edits.
        let saved = project.panel.entries
        let scanned = current.project.panel.entries
        guard saved.count <= scanned.count else { return false }
        var updated = project
        updated.panel.entries = scanned
        guard updated == current.project else { return false }
        var files = Set(project.media.lazy.filter { $0.hasFile && !$0.fileName.isEmpty }.map(\.id))
        for (index, entry) in scanned.enumerated() {
            let file = files.remove(entry.id)
            if index < saved.count, saved[index] == entry { continue }
            guard file != nil, entry.details != nil else { return false }
            var expected = index < saved.count ? saved[index] : PanelEntry(id: entry.id)
            guard expected.details == nil else { return false }
            expected.details = entry.details
            guard expected == entry else { return false }
        }
        return true
    }
}
