import EditorCore
import Foundation

extension AppSession {
    /// Fork the timeline this window still owns, leaving the newer saved edit intact.
    /// Neither a cancelled copy nor a failed write may take the editor or undo away.
    @MainActor
    @discardableResult
    func saveCopyAndClose(_ model: EditorModel) async throws -> UUID {
        guard current === model else { throw SessionError.unsaved }
        let id = try await model.saveRecoveryCopy()
        guard current === model else { throw SessionError.unsaved }
        finish(model)
        return id
    }
}

extension EditorModel {
    @MainActor
    func saveRecoveryCopy() async throws -> UUID {
        guard readyToLeave, !retired else { throw AppSession.SessionError.unsaved }
        player.pause()
        let snapshot = rootProject
        let source = store.savedProject(snapshot.id)
        let sourceFolder = store.folder(snapshot.id)
        let id = UUID()
        let staging = store.root.appendingPathComponent(".recovery-" + id.uuidString, isDirectory: true)
        let destination = store.folder(id)
        let files = FileManager.default
        defer { try? files.removeItem(at: staging) }
        var copy = try await Task.detached(priority: .userInitiated) {
            try Self.stageCopy(snapshot, from: sourceFolder, to: staging, id: id)
        }.value
        try Task.checkCancellation()
        guard readyToLeave, !retired, snapshot == rootProject, source == store.savedProject(snapshot.id) else {
            throw AppSession.SessionError.unsaved
        }
        if let source {
            // Preserve the local recording's transcript if the other window relinked it.
            let transcripts = TranscriptStore(folder: staging.appendingPathComponent("Transcripts"), media: source.media)
            try transcripts.followRelinkHistory(from: source, to: copy)
            try invalidateChangedAnalysis(from: source, to: copy, in: staging)
        }
        copy.name = ProjectStore.copyName(snapshot.name)
        try files.moveItem(at: staging, to: destination)
        do { try store.save(copy) }
        catch {
            try? files.removeItem(at: destination)
            throw error
        }
        voiceOverRecovery.committed(copy, copyOf: snapshot.id)
        return id
    }

    private static func stageCopy(_ original: Project, from source: URL, to staging: URL, id: UUID) throws -> Project {
        var copy = original
        copy.id = id
        let files = FileManager.default
        let media = staging.appendingPathComponent(ProjectArchive.mediaFolder, isDirectory: true)
        try files.createDirectory(at: media, withIntermediateDirectories: true)
        for index in copy.media.indices where copy.media[index].hasFile {
            let name = copy.media[index].fileName
            guard !name.isEmpty else { continue }
            guard name != ".", name != "..", !name.contains("/") else { throw CocoaError(.fileReadInvalidFileName) }
            let url = source.appendingPathComponent(ProjectArchive.mediaFolder).appendingPathComponent(name)
            let target = media.appendingPathComponent(name)
            if files.fileExists(atPath: target.path) { continue }
            do {
                guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                try files.copyItem(at: url, to: target)
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                // A deleted project can still be recovered as an offline timeline.
                copy.media[index].fileName = ""
            }
        }
        // Relinking parks words beside the transcript folder. The recording
        // aliases are needed to match an optimised file to the same source.
        for name in ProjectArchive.sideFolders + ["Previous Transcripts", ".optimized-audio-sources.json"] {
            let url = source.appendingPathComponent(name)
            if files.fileExists(atPath: url.path) {
                try files.copyItem(at: url, to: staging.appendingPathComponent(name))
            }
        }
        return copy
    }
}
