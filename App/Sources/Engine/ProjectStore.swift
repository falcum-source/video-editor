import Combine
import Darwin
import EditorCore
import Foundation

/// The projects on this device: `root/<project id>/` holds `project.json` (the project), `summary.json` (what the
/// projects list shows, written with each save), `thumbnail.jpg` (its picture, `ProjectThumbnailer`) and `Media/`.
/// Used from the main thread.
final class ProjectStore: ObservableObject {
    /// The projects in the app's Documents/Projects folder.
    static let shared = ProjectStore(root: ProjectStore.documents.appendingPathComponent("Projects", isDirectory: true),
                                     reviews: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
                                        .first?.appendingPathComponent("RecordingReviews", isDirectory: true))

    let root: URL
    private let reviews: URL

    func recordingReviews(_ projectID: UUID) -> RecordingReviews {
        RecordingReviews(root: reviews, project: projectID)
    }
    func importReceipts(_ id: UUID) -> URL {
        reviews.appendingPathComponent("PendingImports").appendingPathComponent(id.uuidString)
    }

    func captionDrafts(_ projectID: UUID) -> CaptionDraftLedger {
        CaptionDraftLedger(projectID: projectID, file: reviews.appendingPathComponent(projectID.uuidString + ".drafts"))
    }

    let exportSources: ExportSourceHolds
    let conflicts: ConflictDrafts

    // A window can still own unsaved edits and recordings while backgrounded.
    // Keep only weak references so closing a scene never retains its player.
    private struct OpenEditor { weak var model: EditorModel? }
    private var editors: [OpenEditor] = []

    @MainActor
    func opened(_ model: EditorModel) {
        editors.removeAll { $0.model?.retired != false }
        editors.append(OpenEditor(model: model))
    }

    @MainActor
    func isEditing(_ id: UUID, excluding owner: EditorModel?) -> Bool {
        editors.contains { entry in
            guard let model = entry.model, model !== owner, !model.retired else { return false }
            return model.rootProject.id == id
        }
    }

    /// Every project that could be read, the most recently saved first. Read from each project's small
    /// `summary.json`, so listing many projects stays quick.
    @Published private(set) var summaries: [ProjectSummary] = []
    /// The same projects, read in full. Only for screens that still list whole projects (the old projects screen);
    /// it goes once they use `summaries`, and then `keepsFullProjects` is turned off.
    @Published private(set) var projects: [Project] = []
    /// Whether `projects` is filled. Reading every project in full costs time with many projects.
    var keepsFullProjects = true
    /// Makes each project's picture after it is saved.
    let thumbnailer = ProjectThumbnailer()

    /// Each project as it is on disk, for the projects this store has read or written: an open project is only
    /// written when it differs.
    private var onDisk: [UUID: (project: Project, identity: MediaFileIdentity)] = [:]

    private func cache(_ project: Project) {
        onDisk[project.id] = MediaFileIdentity.readOnWorker(file(project.id)).map { (project, $0) }
    }

    enum Failure: LocalizedError {
        case noSuchProject, noName, changed

        var errorDescription: String? {
            switch self {
            case .noSuchProject: return "That project is no longer on this device."
            case .changed: return "The project changed or was removed. Open it again from Projects."
            case .noName: return "A project needs a name."
            }
        }
    }

    init(root: URL, reviews: URL? = nil) {
        self.root = root
        self.reviews = reviews ?? root.appendingPathComponent(".reviews", isDirectory: true)
        let drafts = self.reviews.appendingPathComponent("TimelineDrafts", isDirectory: true)
        conflicts = ConflictDrafts(root: drafts)
        exportSources = ExportSourceHolds(conflictFolder: drafts)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        reload()
    }

    // MARK: Places

    func folder(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString, isDirectory: true) }

    func mediaFolder(_ id: UUID) -> URL { folder(id).appendingPathComponent("Media", isDirectory: true) }

    /// Where the project's picture is (there may be none yet).
    func thumbnailURL(_ id: UUID) -> URL { folder(id).appendingPathComponent("thumbnail.jpg", isDirectory: false) }

    private func file(_ id: UUID) -> URL { folder(id).appendingPathComponent("project.json", isDirectory: false) }

    private func summaryFile(_ id: UUID) -> URL { folder(id).appendingPathComponent("summary.json", isDirectory: false) }

    // MARK: Reading

    /// Reads the projects folder again.
    func reload() {
        let files = FileManager.default
        let entries = (try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                      options: [.skipsHiddenFiles])) ?? []
        // Read afresh: something else (the Files app, a backup being put back) may have changed them.
        onDisk = [:]
        var found: [ProjectSummary] = []
        for entry in entries {
            // A folder is a project only under the name this store gives it: the project's id. Anything else in
            // there (a copy of a project made in the Files app, a duplicate being made) is left alone.
            let name = entry.lastPathComponent
            guard let id = UUID(uuidString: name), id.uuidString == name,
                  let summary = readSummary(id) else { continue }
            found.append(summary)
        }
        found.sort { $0.modified > $1.modified }
        summaries = found
        if keepsFullProjects {
            projects = found.compactMap { onDisk[$0.id]?.project ?? readProject($0.id) }
        } else if !projects.isEmpty {
            projects = []
        }
    }

    /// The summary of a project in the list.
    func summary(_ id: UUID) -> ProjectSummary? { summaries.first { $0.id == id } }

    /// Whether the project is in the list (it is on this device and can be opened).
    func contains(_ id: UUID) -> Bool { summaries.contains { $0.id == id } }

    /// Cache only. Home must never synchronously load an entire timeline to verify its JPEG.
    func coverSource(_ id: UUID) -> ProjectCoverSource? {
        guard let known = onDisk[id] else { return nil }
        return ProjectCoverSource(project: known.project, revision: known.identity, file: file(id),
                                  jpeg: thumbnailURL(id), reviews: recordingReviews(id))
    }

    /// Reads a whole project to open it.
    func open(_ id: UUID) throws -> Project {
        guard contains(id) else { throw Failure.noSuchProject }
        return try verifiedProject(id)
    }

    /// Files can restore or replace a project without going through this store.
    /// One stat of local project.json keeps a stale cache out of autosave and
    /// relink checks, even for a replacement with the same length and date.
    func savedProject(_ id: UUID) -> Project? {
        guard contains(id) else { return nil }
        if let known = onDisk[id], MediaFileIdentity.readOnWorker(file(id)) == known.identity {
            return known.project
        }
        return readProject(id)
    }

    /// The summary from `summary.json`, or, when there is none or it is older than the project file (a project
    /// saved before summaries existed), made from the project file and written for next time. nil when the
    /// project can't be read or was saved by a newer app.
    private func readSummary(_ id: UUID) -> ProjectSummary? {
        let projectFile = file(id), summaryFile = self.summaryFile(id)
        guard let projectDate = ProjectStore.modified(projectFile) else { return nil }
        var summary: ProjectSummary?
        var old: ProjectSummary?
        if let data = try? Data(contentsOf: summaryFile), let read = try? SummaryFile.decode(data), read.id == id {
            if let summaryDate = ProjectStore.modified(summaryFile), summaryDate >= projectDate {
                summary = read
            } else {
                // The project was written after its summary (the app stopped between the two): only the creation
                // date is still good.
                old = read
            }
        }
        if summary == nil {
            guard let project = readProject(id) else { return nil }
            let created = old?.created
                ?? (try? folder(id).resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? projectDate
            let made = ProjectSummary(project: project, created: min(created, projectDate), modified: projectDate)
            try? ProjectStore.write(SummaryFile.encode(made), to: summaryFile)
            summary = made
        }
        guard var summary, summary.projectFormat <= Project.currentFormat else { return nil }
        withThumbnail(&summary)
        return summary
    }

    private func readProject(_ id: UUID) -> Project? {
        try? verifiedProject(id)
    }

    private func verifiedProject(_ id: UUID) throws -> Project {
        let url = file(id)
        guard let before = MediaFileIdentity.readOnWorker(url),
              let data = try? Data(contentsOf: url) else { throw Failure.noSuchProject }
        let project = try ProjectFile.decode(data)
        guard project.id == id, MediaFileIdentity.readOnWorker(url) == before else { throw Failure.noSuchProject }
        onDisk[id] = (project, before)
        return project
    }

    private func withThumbnail(_ summary: inout ProjectSummary) {
        let url = thumbnailURL(summary.id)
        if let date = ProjectStore.modified(url) {
            summary.thumbnailURL = url
            summary.thumbnailDate = date
        } else {
            summary.thumbnailURL = nil
            summary.thumbnailDate = nil
        }
    }

    // MARK: Changing

    /// Makes an empty project and saves it. A name of nothing but spaces becomes "Untitled".
    @discardableResult
    func create(name: String, settings: ProjectSettings = ProjectSettings()) throws -> Project {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = Project(name: name.isEmpty ? "Untitled" : name, settings: settings)
        do {
            try FileManager.default.createDirectory(at: mediaFolder(project.id), withIntermediateDirectories: true)
            try save(project)
        } catch {
            // Not half a project left behind: a folder without a project file would never be listed or removed.
            try? FileManager.default.removeItem(at: folder(project.id))
            throw error
        }
        return project
    }

    /// A new project or an explicit write without a loaded editor.
    func save(_ project: Project) throws {
        try save(project, replacing: MediaFileIdentity.readOnWorker(file(project.id)))
    }

    /// Bind the write to the revision that supplied the editor's baseline.
    /// Taking a fresh stat here could silently adopt a replacement from Files.
    func saveChanges(_ project: Project, from base: Project?) throws {
        if let base {
            guard let known = onDisk[project.id], known.project == base else { throw Failure.changed }
            try save(project, replacing: known.identity)
        } else {
            try save(project, replacing: nil)
        }
    }

    private func save(_ project: Project, replacing revision: MediaFileIdentity?) throws {
        let data = try ProjectFile.encode(project)
        if revision == nil {
            try FileManager.default.createDirectory(at: folder(project.id), withIntermediateDirectories: true)
        }
        let published = try ProjectWrite.publish(data, to: file(project.id), replacing: revision)
        onDisk[project.id] = (project, published)
        let now = Date()
        var fresh = ProjectSummary(project: project, created: summary(project.id)?.created ?? now, modified: now)
        // The summary is only a quicker way to read the list: without it the next launch reads the project itself.
        try? ProjectStore.write(SummaryFile.encode(fresh), to: summaryFile(project.id))
        withThumbnail(&fresh)
        var list = summaries
        list.removeAll { $0.id == project.id }
        list.insert(fresh, at: 0)
        summaries = list
        if keepsFullProjects {
            var full = projects
            full.removeAll { $0.id == project.id }
            full.insert(project, at: 0)
            projects = full
        }
    }

    /// A copy of a saved project with all its media, named "<name> copy", listed first. Save the project first if
    /// it is open (`AppSession.duplicateProject` does).
    @discardableResult
    func duplicate(_ id: UUID, restoring: Project? = nil) throws -> ProjectSummary {
        guard contains(id) else { throw Failure.noSuchProject }
        let files = FileManager.default
        let newID = UUID()
        // Made in a hidden folder and then given its name: a copy that failed half-way is never listed.
        let making = root.appendingPathComponent(".duplicate-" + newID.uuidString, isDirectory: true)
        do {
            VersionKeeper.flush(projectFolder: folder(id))
            let recovery = VoiceOverRecovery(project: id, media: mediaFolder(id))
            guard let snapshot = savedProject(id), let revision = onDisk[id]?.identity else { throw Failure.noSuchProject }
            let sources = try ProjectCopySources(folder: folder(id), project: snapshot, revision: revision, restoring: restoring)
            var excluded = try recovery.privateRecordings(in: snapshot)
            excluded.formUnion(try MediaImportReceipt.unpublished(in: importReceipts(id), saved: snapshot, restoring: restoring))
            if excluded.isEmpty {
                try files.copyItem(at: folder(id), to: making)
            } else {
                // Skip private takes and unfinished imports before copying.
                // Even a failed duplicate must not leave a second recording.
                try files.createDirectory(at: making, withIntermediateDirectories: false)
                for source in try files.contentsOfDirectory(at: folder(id), includingPropertiesForKeys: nil) {
                    let target = making.appendingPathComponent(source.lastPathComponent)
                    if source.lastPathComponent.caseInsensitiveCompare("Media") == .orderedSame {
                        try files.createDirectory(at: target, withIntermediateDirectories: false)
                        for file in try files.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
                        where !excluded.contains(file.lastPathComponent.lowercased()) {
                            try files.copyItem(at: file, to: target.appendingPathComponent(file.lastPathComponent))
                        }
                    } else {
                        try files.copyItem(at: source, to: target)
                    }
                }
            }
            let projectFile = making.appendingPathComponent("project.json", isDirectory: false)
            var project = try ProjectFile.decode(Data(contentsOf: projectFile))
            guard excluded.isEmpty || project == snapshot else { throw Failure.changed }
            project.id = newID
            project.name = ProjectStore.copyName(project.name)
            try ProjectStore.write(ProjectFile.encode(project), to: projectFile)
            let now = Date()
            let summary = ProjectSummary(project: project, created: now, modified: now)
            try ProjectStore.write(SummaryFile.encode(summary),
                                   to: making.appendingPathComponent("summary.json", isDirectory: false))
            try recordingReviews(id).transfer(snapshot.media + (restoring?.media ?? []), from: mediaFolder(id),
                                             to: recordingReviews(newID), in: making.appendingPathComponent("Media"))
            guard sources.unchanged else { throw Failure.changed }
            try files.moveItem(at: making, to: folder(newID))
            cache(project)
            guard let listed = readSummary(newID) else { throw Failure.noSuchProject }
            summaries.insert(listed, at: 0)
            if keepsFullProjects { projects.insert(project, at: 0) }
            return listed
        } catch {
            try? files.removeItem(at: making)
            try? files.removeItem(at: recordingReviews(newID).file)
            throw error
        }
    }

    /// Removes a project and its media for good. Ask the user first. False if it is still there afterwards.
    @discardableResult
    func delete(_ id: UUID, reviewed: ProjectDeletion? = nil) -> Bool {
        // An unlisted project is removable only from a reviewed damage notice.
        guard contains(id) || reviewed?.damaged == true else { return reviewed == nil }
        VersionKeeper.flush(projectFolder: folder(id))
        if let reviewed {
            guard reviewed.id == id, MediaFileIdentity.readOnWorker(file(id)) == reviewed.revision else { return false }
        }
        thumbnailer.cancel(id)
        try? FileManager.default.removeItem(at: folder(id))
        guard !FileManager.default.fileExists(atPath: file(id).path) else { return false }
        if let source = coverSource(id) { try? FileManager.default.removeItem(at: source.receipt) }
        try? FileManager.default.removeItem(at: recordingReviews(id).file)
        try? FileManager.default.removeItem(at: captionDrafts(id).file)
        try? FileManager.default.removeItem(at: importReceipts(id))
        try? FileManager.default.removeItem(at: SpeakerReviewReceipt.directory(folder(id)))
        summaries.removeAll { $0.id == id }
        projects.removeAll { $0.id == id }
        onDisk[id] = nil
        return true
    }

    /// Renames a project that isn't open (an open one is renamed through its model: `AppSession.renameProject`).
    /// Throws if the project isn't in the list or the new name is nothing but spaces.
    func rename(_ id: UUID, to name: String) throws {
        guard var project = savedProject(id) else { throw Failure.noSuchProject }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw Failure.noName }
        guard name != project.name else { return }
        let base = project
        project.name = name
        try saveChanges(project, from: base)
    }

    /// Called when the project's picture was written or removed, so the list shows the new one.
    func thumbnailChanged(_ id: UUID) {
        guard let i = summaries.firstIndex(where: { $0.id == id }) else { return }
        var summary = summaries[i]
        withThumbnail(&summary)
        if summary != summaries[i] { summaries[i] = summary }
    }

    // MARK: Helpers

    /// "Trip copy" for "Trip".
    static func copyName(_ name: String) -> String { name + " copy" }

    /// Written to a temporary file beside the old one, which is then replaced by it.
    static func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
    }

    private static func modified(_ url: URL) -> Date? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            ?? .distantPast
    }

    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }
}

/// Encoding and writing a long timeline can outlast a restore from Files.
/// Stage once, then recheck the exact revision just before the atomic rename.
enum ProjectWrite {
    static func publish(_ data: Data, to url: URL, replacing revision: MediaFileIdentity?) throws -> MediaFileIdentity {
        let draft = url.deletingLastPathComponent().appendingPathComponent(".project-" + UUID().uuidString)
        try data.write(to: draft, options: .atomic)
        var moved = false
        defer { if !moved { try? FileManager.default.removeItem(at: draft) } }
        guard let staged = MediaFileIdentity.readOnWorker(draft), staged.byteCount == data.count else {
            throw CocoaError(.fileWriteUnknown)
        }
        if let revision {
            guard MediaFileIdentity.readOnWorker(url) == revision else { throw ProjectStore.Failure.changed }
            guard rename(draft.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } else if renamex_np(draft.path, url.path, UInt32(RENAME_EXCL)) != 0 {
            if errno == EEXIST { throw ProjectStore.Failure.changed }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        moved = true
        // Never associate the in-memory edit with somebody else's new inode.
        guard let published = MediaFileIdentity.readOnWorker(url), staged.matchesAfterRename(published) else {
            throw ProjectStore.Failure.changed
        }
        return published
    }
}

/// Files can replace the project while a large folder is being duplicated.
/// Include media unique to a restored snapshot, even when it is offline now.
struct ProjectCopySources: Sendable {
    static let sideNames = ProjectArchive.sideFolders + ["Previous Transcripts", ".optimized-audio-sources.json"]
    private let files: [(URL, MediaFileIdentity?)]
    private let folder: URL
    private let sidecars: [URL: MediaFileIdentity]

    init(folder: URL, project: Project, revision: MediaFileIdentity?, restoring: Project? = nil,
         opened: [String: MediaFileIdentity] = [:]) throws {
        self.folder = folder
        sidecars = try Self.sideFiles(in: folder)
        let media = folder.appendingPathComponent("Media", isDirectory: true)
        let index = folder.appendingPathComponent(VersionIndex.folderName, isDirectory: true)
            .appendingPathComponent(VersionIndex.indexFileName)
        var urls: Set<URL> = [index]
        if FileManager.default.fileExists(atPath: media.path) {
            guard try FileManager.default.attributesOfItem(atPath: media.path)[.type] as? FileAttributeType == .typeDirectory
            else { throw ProjectStore.Failure.changed }
        }
        for item in project.media + (restoring?.media ?? []) where item.hasFile && !item.fileName.isEmpty {
            let name = item.fileName
            guard name != ".", name != "..", !name.unicodeScalars.contains("/"), !name.unicodeScalars.contains("\0")
            else { throw ProjectStore.Failure.changed }
            urls.insert(media.appendingPathComponent(name, isDirectory: false))
        }
        var tracked: [(URL, MediaFileIdentity?)] = []
        for url in urls {
            let identity = MediaFileIdentity.readOnWorker(url)
            guard identity != nil || !FileManager.default.fileExists(atPath: url.path) else {
                throw ProjectStore.Failure.changed
            }
            if let identity, let known = opened[url.lastPathComponent], known != identity {
                throw ProjectStore.Failure.changed
            }
            tracked.append((url, identity))
        }
        tracked.append((folder.appendingPathComponent("project.json"), revision))
        files = tracked
    }

    /// Project JSON does not change when someone edits words, picks a mic
    /// or saves a LUT. Track additions and removals as well as replacements.
    private static func sideFiles(in folder: URL) throws -> [URL: MediaFileIdentity] {
        let manager = FileManager.default
        var result: [URL: MediaFileIdentity] = [:]
        var work = sideNames.map { folder.appendingPathComponent($0, isDirectory: false) }
        while let url = work.popLast() {
            try Task.checkCancellation()
            if let revision = MediaFileIdentity.readOnWorker(url) {
                result[url] = revision
                continue
            }
            let attributes: [FileAttributeKey: Any]
            do { attributes = try manager.attributesOfItem(atPath: url.path) }
            catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                continue
            }
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw ProjectStore.Failure.changed }
            work += try manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        }
        return result
    }

    var unchanged: Bool {
        files.allSatisfy { url, original in
            let current = MediaFileIdentity.readOnWorker(url)
            return current == original && (current != nil || !FileManager.default.fileExists(atPath: url.path))
        } && (try? Self.sideFiles(in: folder)) == sidecars
    }
}
