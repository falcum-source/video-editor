import EditorCore
import Foundation

// Archives (one `.destinova` file per project, to share or keep), opening them, iCloud Drive, and crash recovery,
// for the projects list. See docs/effects-and-keyframes.md, "Project archives, versions and recovery".
extension AppSession {
    // MARK: Archives

    /// Packs a project into a `.destinova` file in the temporary folder, to share (AirDrop, Files) or save to
    /// iCloud (`saveArchiveToCloud`). The open project is saved first. `progress` gets 0…1 on the main thread.
    @MainActor
    func exportArchive(_ id: UUID, options: ArchiveOptions = ArchiveOptions(),
                       progress: @escaping @MainActor (Double) -> Void = { _ in }) async throws -> ArchiveExport {
        let project = try projectForArchive(id)
        return try await ProjectArchiver.forSharing(project, from: store.folder(id), options: options) { value in
            Task { @MainActor in progress(value) }
        }
    }

    @MainActor
    private func projectForArchive(_ id: UUID) throws -> Project {
        if let current, current.project.id == id, !current.ownsSavedSource() || !current.saveNow() { throw SessionError.unsaved }
        guard let project = store.savedProject(id) else { throw ArchiveFailure.nothingToShare }
        return project
    }

    /// Opens a `.destinova` file as a new project (a new id, so opening the same file twice gives two projects),
    /// listed first and not opened. The hook for the document type: the app's root calls this from `.onOpenURL`
    /// (AirDrop, "Open in Destinova Studio" in Files) and for files picked with `fileImporter`
    /// (`ProjectArchiver.contentType`). Security-scoped and iCloud files are handled here.
    /// Media whose files weren't in the archive is unlinked: the result lists it, to relink in the editor.
    @MainActor
    @discardableResult
    func importArchive(url: URL, progress: @escaping @MainActor (Double) -> Void = { _ in }) async throws -> ArchiveImport {
        try await importArchive(url: url, requireCloud: false, progress: progress)
    }

    @MainActor
    private func importArchive(url: URL, requireCloud: Bool,
                               progress: @escaping @MainActor (Double) -> Void) async throws -> ArchiveImport {
        let root = store.root
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) { () throws -> ArchiveImport in
            try Task.checkCancellation()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            var coordinationError: NSError?
            var outcome: Result<ArchiveImport, Error> = .failure(ArchiveFailure.notAnArchive)
            // Coordinated, so a file in iCloud Drive or another app's folder is whole while it is read.
            NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { readable in
                outcome = Result {
                    try Task.checkCancellation()
                    try CloudArchives.checkForImport(CloudArchives.state(of: readable, requireCloud: requireCloud))
                    return try ProjectArchiver.unpack(readable, intoProjectsFolder: root) { value in
                        Task { @MainActor in progress(value) }
                    }
                }
            }
            if let coordinationError { throw coordinationError }
            return try outcome.get()
        }
        let result = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        store.reload()
        return result
    }

    /// What an archive holds (name, size, media), without opening it.
    func archiveManifest(url: URL) throws -> ArchiveManifest {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try ProjectArchiver.readManifest(url)
    }

    // MARK: iCloud Drive

    /// Whether the iCloud Drive folder can be used (the app has the capability and the user is signed in).
    func cloudArchivesAvailable() async -> Bool { await CloudArchives.folder() != nil }

    /// For callers that only need the location. A duplicate name leaves the existing archive intact.
    @MainActor
    func saveArchiveToCloud(_ id: UUID, options: ArchiveOptions = ArchiveOptions(),
                            progress: @escaping @MainActor (Double) -> Void = { _ in }) async throws -> URL {
        try await saveArchiveToCloudWithDetails(id, options: options, progress: progress).url
    }

    /// Includes the manifest and any warnings about missing or untrimmed media.
    @MainActor
    func saveArchiveToCloudWithDetails(_ id: UUID, options: ArchiveOptions = ArchiveOptions(),
                                       progress: @escaping @MainActor (Double) -> Void = { _ in }) async throws -> ArchiveExport {
        guard let folder = await CloudArchives.folder() else { throw CloudArchives.Failure.unavailable }
        let project = try projectForArchive(id)
        return try await CloudArchives.save(project, from: store.folder(id), in: folder, options: options) { value in
            Task { @MainActor in progress(value) }
        }
    }

    /// The archives in the iCloud Drive folder, newest first.
    func cloudArchives() async -> [CloudArchives.Item] { await CloudArchives.list() }

    /// Downloads an archive of the iCloud Drive folder if needed and opens it as a new project.
    @MainActor
    @discardableResult
    func importCloudArchive(_ item: CloudArchives.Item,
                            progress: @escaping @MainActor (Double) -> Void = { _ in }) async throws -> ArchiveImport {
        let url = try await CloudArchives.download(item)
        return try await importArchive(url: url, requireCloud: true, progress: progress)
    }

    // MARK: Crash recovery

    /// Looks for projects whose file can't be read and fills `recoveries`. Called at launch; quick to call again.
    @MainActor
    func checkForRecoveries() async {
        let root = store.root
        let found = await Task.detached(priority: .utility) { ProjectRecovery.scan(root) }.value
        recoveries = found
    }

    /// Brings a project back to its newest readable version (the damaged file is kept aside in its folder), lists
    /// it again and gives its id, ready for `openProject`.
    @MainActor
    @discardableResult
    func recover(_ recovery: ProjectRecovery) throws -> UUID {
        // Closing would save the open project before the recovery check.
        guard current?.project.id != recovery.id else { throw ProjectRecovery.Failure.changed }
        try recovery.recover(in: store.root)
        recoveries.removeAll { $0.id == recovery.id }
        store.reload()
        return recovery.id
    }

    /// Leaves a damaged project as it is and stops offering to recover it (until the next launch).
    @MainActor
    func dismissRecovery(_ recovery: ProjectRecovery) {
        recoveries.removeAll { $0.id == recovery.id }
    }
}
