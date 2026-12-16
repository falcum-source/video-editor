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
}
