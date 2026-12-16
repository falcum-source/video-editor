import EditorCore
import Foundation

/// The confirmation belongs to one revision, even when another window has
/// the same project open or Files replaces its contents under the same name.
struct ProjectDeletion: Equatable {
    let id: UUID
    let name: String
    let revision: MediaFileIdentity
    let damaged: Bool

    enum Failure: LocalizedError {
        case open, conflict, newer, recording, exporting, damaged, failed

        var errorDescription: String? {
            switch self {
            case .open: return "Close this project in the other window before deleting it."
            case .conflict: return "An unsaved timeline needs this project. Recover a copy or discard the draft at the top of Projects first."
            case .newer: return "A newer version of the app saved this project. Update the app to manage it."
            case .recording: return "This project has an unfinished voice-over. Recover or discard the take before deleting it."
            case .exporting: return "An export needs this project. Wait for it to finish or cancel it in Export queue. If the queue couldn’t save, tap Retry save there."
            case .damaged: return "Confirm deletion of the damaged project and its media first."
            case .failed: return "Couldn’t delete this project."
            }
        }
    }
}

extension AppSession {
    @MainActor
    func reviewDeletion(_ id: UUID, name: String, excluding owner: EditorModel? = nil) throws -> ProjectDeletion {
        guard !store.isEditing(id, excluding: owner) else { throw ProjectDeletion.Failure.open }
        guard !store.conflicts.protects(id) else {
            store.conflicts.refresh()
            throw ProjectDeletion.Failure.conflict
        }
        guard !store.exportSources.needsProject(id) else { throw ProjectDeletion.Failure.exporting }
        let folder = store.folder(id)
        let file = folder.appendingPathComponent("project.json")
        let type = try FileManager.default.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType
        guard type == .typeDirectory, let revision = MediaFileIdentity.readOnWorker(file) else {
            throw ProjectStore.Failure.changed
        }

        let snapshot: Project
        let damaged: Bool
        if let saved = store.savedProject(id) {
            guard saved.name == name else { throw ProjectStore.Failure.changed }
            snapshot = saved
            damaged = false
        } else {
            // A locked file, a newer format and a missing project are not
            // damaged files. Allow only a confirmed, readable set of bytes.
            switch ProjectFileHealth.check(try Data(contentsOf: file)) {
            case .damaged:
                var empty = Project(name: name)
                empty.id = id
                snapshot = empty
                damaged = true
            case .newerFormat: throw ProjectDeletion.Failure.newer
            case .good, .missing: throw ProjectStore.Failure.changed
            }
        }
        let takes = VoiceOverRecovery(project: id, media: store.mediaFolder(id))
        guard try takes.privateRecordings(in: snapshot).isEmpty else { throw ProjectDeletion.Failure.recording }
        guard MediaFileIdentity.readOnWorker(file) == revision else { throw ProjectStore.Failure.changed }
        return ProjectDeletion(id: id, name: name, revision: revision, damaged: damaged)
    }

    @MainActor
    func deleteProject(_ reviewed: ProjectDeletion, confirmDamage: Bool = false) throws {
        guard !reviewed.damaged || confirmDamage else { throw ProjectDeletion.Failure.damaged }
        guard try reviewDeletion(reviewed.id, name: reviewed.name) == reviewed else { throw ProjectStore.Failure.changed }
        guard store.delete(reviewed.id, reviewed: reviewed) else { throw ProjectDeletion.Failure.failed }
        didDeleteProject(reviewed.id)
    }
}
