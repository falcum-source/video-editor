import EditorCore
import Foundation

// Saved versions of the open project (VersionKeeper.swift): automatic ones every few minutes of editing and
// before risky operations, named ones when the user asks, and putting one back.
extension EditorModel {
    /// The project's saved versions, newest first. Observe `versionKeeper` to redraw when it changes.
    var versions: [ProjectVersion] { versionKeeper.versions }

    /// "Save version": keeps the project as it is now under a name (blank: "Version N"; a name in use gets " 2").
    /// Named versions are never pruned.
    @discardableResult
    func saveVersion(name: String) -> ProjectVersion? {
        saveNow()
        let version = versionKeeper.take(rootProject, kind: .manual, name: versionKeeper.manualName(name))
        if version == nil { message = "Couldn't save a version of the project." }
        return version
    }

    /// Keeps the project as it is right before an operation that changes much at once ("Before Nest"). Called by
    /// the engine itself (nest, remove unused media, normalise, relink, project settings, restoring a version).
    func snapshotBefore(_ operation: String) {
        guard !isDragging else { return }
        versionKeeper.take(rootProject, kind: .beforeOperation, name: VersionIndex.beforeName(operation))
    }

    /// Puts a saved version back.
    /// - In place (`asCopy` false): the project becomes the version, as one undo step ("Restore version"); the
    ///   project as it was is kept as a version first. Gives this project's id.
    /// - As a copy: a new project "<name> (<version name>)" with this project's media, not opened. Gives its id.
    /// Media whose files are gone since (removed as unused) comes back unlinked, and `message` says so.
    @MainActor
    @discardableResult
    func restoreVersion(_ version: ProjectVersion, asCopy: Bool) async throws -> UUID {
        var restored = try versionKeeper.project(of: version)
        if asCopy {
            saveNow()
            let copy = try store.duplicate(rootProject.id)
            let copyFolder = store.folder(copy.id)
            // The copy starts its own history.
            try? FileManager.default.removeItem(at: copyFolder.appendingPathComponent(VersionIndex.folderName))
            restored.id = copy.id
            restored.name = "\(restored.name) (\(version.name))"
            let missing = EditorModel.unlinkMissingFiles(&restored, in: store.mediaFolder(copy.id))
            try store.save(restored)
            if missing > 0 { message = EditorModel.missingNote(missing) }
            return copy.id
        }
        restored.id = rootProject.id
        let missing = EditorModel.unlinkMissingFiles(&restored, in: library.folder)
        snapshotBefore("Restore version")
        // Opened before the step is made, as for new media: the player gets its timeline the moment it changes.
        await library.open(restored.media)
        cancelDrag()
        // Back to the main timeline: the version may not have the nested sequence that is open.
        timelinePath = []
        timelineTimes = []
        selection = nil
        guard edit("Restore version", { $0 = restored }) else { throw EditError.outOfRange }
        if missing > 0 { message = EditorModel.missingNote(missing) }
        return rootProject.id
    }

    /// Removes a saved version for good.
    func deleteVersion(_ id: UUID) { versionKeeper.remove(id) }

    /// Renames a saved version (it then counts as the user's own and is kept). False for a blank name.
    @discardableResult
    func renameVersion(_ id: UUID, to name: String) -> Bool { versionKeeper.rename(id, to: name) }

    /// Media items whose file isn't in `folder` are unlinked (`fileName` empty), so relinking can find them.
    private static func unlinkMissingFiles(_ project: inout Project, in folder: URL) -> Int {
        var count = 0
        for i in project.media.indices where project.media[i].hasFile && !project.media[i].fileName.isEmpty {
            let file = folder.appendingPathComponent(project.media[i].fileName)
            if !FileManager.default.fileExists(atPath: file.path) {
                project.media[i].fileName = ""
                count += 1
            }
        }
        return count
    }

    private static func missingNote(_ count: Int) -> String {
        count == 1 ? "1 media file of that version is no longer on this device: relink it to use it."
            : "\(count) media files of that version are no longer on this device: relink them to use them."
    }
}

extension VersionKeeper {
    /// The name a manual version gets (VersionIndex.manualName on the current list).
    func manualName(_ wanted: String) -> String { VersionIndex(versions: versions).manualName(wanted) }
}
