import AVFoundation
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
        guard ownsSavedSource(), saveNow() else { return nil }
        let version = versionKeeper.take(rootProject, kind: .manual, name: versionKeeper.manualName(name))
        if version == nil { message = "Couldn't save a version of the project." }
        return version
    }

    /// Keeps the project as it is right before an operation that changes much at once ("Before Nest"). Called by
    /// the engine itself (nest, remove unused media, normalise, relink, project settings, restoring a version).
    func snapshotBefore(_ operation: String) {
        guard !isDragging, ownsSavedSource() else { return }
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
        guard !retired, asCopy || ownsSavedSource() else { throw AppSession.SessionError.unsaved }
        var restored = try versionKeeper.project(of: version)
        if asCopy {
            // The version supplies the timeline. Copy only the saved project folder
            // and its media, without flushing or overwriting this window's pending edits.
            let copy = try store.duplicate(rootProject.id, restoring: restored)
            var complete = false
            defer { if !complete { store.delete(copy.id) } }
            // duplicate decodes the copied project file. Its recordings may differ
            // from this editor's if another window relinked one or a save is pending.
            guard let source = store.savedProject(copy.id) else { throw ProjectStore.Failure.noSuchProject }
            let copyFolder = store.folder(copy.id)
            // Neither the current edit's history nor its playhead picture belongs
            // to the restored timeline. Leave a failed cleanup to the rollback.
            let versions = copyFolder.appendingPathComponent(VersionIndex.folderName)
            for url in [versions, store.thumbnailURL(copy.id)] where FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            restored.id = copy.id
            restored.name = "\(restored.name) (\(version.name))"
            let copied = TranscriptStore(folder: copyFolder.appendingPathComponent("Transcripts"), media: source.media)
            let missing = EditorModel.unlinkMissingFiles(&restored, in: store.mediaFolder(copy.id),
                                                         current: source, transcripts: copied)
            try invalidateChangedAnalysis(from: source, to: restored, in: copyFolder)
            try copied.followRelinkHistory(from: source, to: restored)
            try store.save(restored)
            complete = true
            if missing > 0 { message = EditorModel.missingNote(missing) }
            return copy.id
        }
        restored.id = rootProject.id
        let before = rootProject
        let missing = EditorModel.unlinkMissingFiles(&restored, in: library.folder, current: before, transcripts: transcripts)
        // Probe the target without changing the live player. A stale or unreadable
        // transcript must leave every recording and its track selection in place.
        let checks = await library.checkSources(restored.media, restoring: true)
        let prepared = checks.filter(\.changed)
        let unavailable = checks.first { $0.next == nil && !$0.item.fileName.isEmpty }?.item
        try Task.checkCancellation()
        guard !isGone, !isDragging, rootProject == before,
              checks.allSatisfy({ library.entry($0.item.id)?.loadID == $0.previous }) else { throw EditError.outOfRange }
        guard versionKeeper.isCurrent(version) else { throw VersionKeeper.Changed() }
        guard ownsSavedSource() else { throw AppSession.SessionError.unsaved }
        if restored == before {
            for check in prepared { library.publish(check) }
            mediaManager.sourcesChanged(prepared, restoring: true)
            if let unavailable, message == nil { message = "Check the tracks in “\(unavailable.name)” or relink it in Project media." }
            return before.id
        }
        try await versionKeeper.saveBeforeRestoring(before, target: version) {
            try await self.library.verifyRestoreSources(checks)
        }
        guard !isGone, !isDragging, rootProject == before, ownsSavedSource(),
              checks.allSatisfy({ library.entry($0.item.id)?.loadID == $0.previous }) else {
            throw AppSession.SessionError.unsaved
        }
        try invalidateChangedAnalysis(from: before, to: restored, in: store.folder(before.id))
        try transcripts.followRelinkHistory(from: before, to: restored)
        var unchangedNames: [MediaLibrary.SourceCheck] = []
        for check in prepared {
            library.publish(check)
            if before.mediaItem(check.item.id)?.fileName == check.item.fileName { unchangedNames.append(check) }
        }
        // Back to the main timeline: the version may not have the nested sequence that is open.
        timelinePath = []
        timelineTimes = []
        selection = nil
        guard edit("Restore version", { $0 = restored }) else { throw EditError.outOfRange }
        mediaManager.sourcesChanged(unchangedNames, restoring: true, needsReload: false)
        if let unavailable, message == nil { message = "Check the tracks in “\(unavailable.name)” or relink it in Project media." }
        if missing > 0 { message = EditorModel.missingNote(missing) }
        return rootProject.id
    }

    /// Removes a saved version for good.
    @discardableResult
    func deleteVersion(_ id: UUID, reviewed: ProjectVersion? = nil) -> Bool {
        ownsSavedSource() && versionKeeper.remove(id, reviewed: reviewed)
    }

    /// Renames a saved version (it then counts as the user's own and is kept). False for a blank name.
    @discardableResult
    func renameVersion(_ id: UUID, to name: String, reviewed: ProjectVersion? = nil) -> Bool {
        ownsSavedSource() && versionKeeper.rename(id, to: name, reviewed: reviewed)
    }

    /// Media items whose file isn't in `folder` are unlinked (`fileName` empty), so relinking can find them.
    private static func unlinkMissingFiles(_ project: inout Project, in folder: URL,
                                           current: Project, transcripts: TranscriptStore) -> Int {
        var count = 0
        for i in project.media.indices where project.media[i].hasFile && !project.media[i].fileName.isEmpty {
            let file = folder.appendingPathComponent(project.media[i].fileName)
            if !FileManager.default.fileExists(atPath: file.path) {
                // Closing after Optimise Media can remove either copy. Only the
                // optimiser can attest that the remaining file is the same recording.
                let old = project.media[i]
                if old.kind == .video, let available = current.mediaItem(old.id), available.kind == .video,
                   available.fileName != old.fileName,
                   transcripts.sameRecording(id: old.id, source: old.fileName, candidate: available.fileName),
                   available.duration == old.duration, available.width == old.width, available.height == old.height,
                   available.hasAudio == old.hasAudio, available.audioStreamCount == old.audioStreamCount,
                   let streams = available.audioStreams, streams.count == available.audioStreamCount,
                   Set(streams.map(\.trackID)).count == streams.count,
                   streams.indices.allSatisfy({ streams[$0].index == $0 && streams[$0].trackID != 0 }),
                   (try? folder.appendingPathComponent(available.fileName)
                       .resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    project.media[i].fileName = available.fileName
                    project.media[i].audioStreams = streams
                    project.media[i].frameRate = available.frameRate
                    continue
                }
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
