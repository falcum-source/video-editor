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
        let revision = MediaFileIdentity.readOnWorker(sourceFolder.appendingPathComponent(ProjectArchive.projectPath))
        var loaded: [String: MediaFileIdentity] = [:]
        for item in snapshot.media where item.hasFile && !item.fileName.isEmpty {
            if let opened = library.waveformSource(item)?.fileIdentity {
                if let previous = loaded[item.fileName], previous != opened { throw ProjectStore.Failure.changed }
                loaded[item.fileName] = opened
            }
        }
        let opened = loaded
        let worker = Task.detached(priority: .userInitiated) {
            let check = try ProjectCopySources(folder: sourceFolder, project: snapshot, revision: revision, opened: opened)
            let copied = try Self.stageCopy(snapshot, from: sourceFolder, to: staging, id: id)
            return (copied, check)
        }
        let (staged, check) = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        guard readyToLeave, !retired else { throw AppSession.SessionError.unsaved }
        guard snapshot == rootProject, source == store.savedProject(snapshot.id) else { throw ProjectStore.Failure.changed }
        var copy = staged
        let transcripts = TranscriptStore(folder: staging.appendingPathComponent("Transcripts"),
                                          media: source?.media ?? snapshot.media)
        if let source {
            // Select this editor's recording before clearing any missing file
            // bindings. A relink in another window may have parked its words.
            try transcripts.followRelinkHistory(from: source, to: snapshot)
            try invalidateChangedAnalysis(from: source, to: copy, in: staging)
        }
        try transcripts.markNewlyOffline(from: snapshot, to: copy)
        let reviews = store.recordingReviews(id)
        var published = false
        defer { if !published { try? files.removeItem(at: reviews.file) } }
        try store.recordingReviews(snapshot.id).transfer(copy.media, from: store.mediaFolder(snapshot.id),
            to: reviews, in: staging.appendingPathComponent(ProjectArchive.mediaFolder))
        guard check.unchanged else { throw ProjectStore.Failure.changed }
        try Task.checkCancellation()
        copy.name = ProjectStore.copyName(snapshot.name)
        try files.moveItem(at: staging, to: destination)
        do {
            try store.save(copy)
            published = true
        } catch {
            try? files.removeItem(at: destination)
            throw error
        }
        store.conflicts.clear(conflictOwner)
        voiceOverRecovery.committed(copy, copyOf: snapshot.id)
        return id
    }

    private static func stageCopy(_ original: Project, from source: URL, to staging: URL, id: UUID) throws -> Project {
        var copy = original
        copy.id = id
        let files = FileManager.default
        let media = staging.appendingPathComponent(ProjectArchive.mediaFolder, isDirectory: true)
        try files.createDirectory(at: media, withIntermediateDirectories: true)
        var copied = Set<Data>()
        for index in copy.media.indices where copy.media[index].hasFile {
            try Task.checkCancellation()
            let name = copy.media[index].fileName
            guard !name.isEmpty else { continue }
            guard name != ".", name != "..", !name.contains("/") else { throw CocoaError(.fileReadInvalidFileName) }
            let url = source.appendingPathComponent(ProjectArchive.mediaFolder).appendingPathComponent(name)
            let target = media.appendingPathComponent(name)
            if !copied.insert(Data(name.utf8)).inserted {
                if !files.fileExists(atPath: target.path) { copy.media[index].fileName = "" }
                continue
            }
            guard !files.fileExists(atPath: target.path) else { throw ProjectStore.Failure.changed }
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
        for name in ProjectCopySources.sideNames {
            try Task.checkCancellation()
            let url = source.appendingPathComponent(name)
            if files.fileExists(atPath: url.path) {
                try files.copyItem(at: url, to: staging.appendingPathComponent(name))
            }
        }
        return copy
    }
}
