import EditorCore
import Foundation

// Sharing the open project as one `.destinova` file (ProjectArchiver.swift), and checking its media files.
extension EditorModel {
    /// Saves, then packs the whole project (whatever timeline is open) into a `.destinova` file in the temporary
    /// folder, to share (AirDrop, Files) or keep. `options.media`: `.all`, `.trimmed` (only the used parts of
    /// video and sound, `options.handle` either side, without re-encoding where possible) or `.none`.
    /// `progress` gets 0…1 on the main thread. The result's `notes` are for the user (files missing, media kept
    /// whole).
    @MainActor
    func exportArchive(options: ArchiveOptions = ArchiveOptions(),
                       progress: @escaping @MainActor (Double) -> Void = { _ in }) async throws -> ArchiveExport {
        saveNow()
        let project = rootProject
        let url = try ProjectArchiver.temporaryURL(for: project.name)
        return try await ProjectArchiver.export(project, from: store.folder(project.id), to: url, options: options) { value in
            Task { @MainActor in progress(value) }
        }
    }

    /// Media items with a file that isn't in the project's media folder: unlinked ones (from another editor's
    /// project or an archive without media) and any whose file has gone. Every file the app imports is copied
    /// into the project, so there is nothing outside it to collect: these are the only files a project can lack.
    var mediaWithoutFiles: [MediaItem] {
        rootProject.media.filter { item in
            item.hasFile && (item.fileName.isEmpty
                || !FileManager.default.fileExists(atPath: library.url(item).path))
        }
    }
}
