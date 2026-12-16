import EditorCore
import Foundation

// Reading another editor's timeline file and finding its footage in a folder (`ProjectImportView`,
// `RelinkMediaView`). The relinking of one file is `relink(mediaID:to:)` (EditorModel+Import.swift).
extension EditorModel {
    /// Reads an exported timeline (FCPXML, an FCPXMLD package, Final Cut Pro 7 XML or an EDL) into a new project,
    /// not saved yet. The file may be security-scoped (Files app); it is read and parsed off the main thread.
    /// `frameRate` is only used for an EDL. Throws `EditorCore.ImportError` for a file that isn't a timeline.
    @MainActor
    func previewProjectImport(from url: URL, frameRate: FrameRate?) async throws -> ImportedProject {
        try await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let data = try EditorModel.readTimeline(at: url)
            return try ProjectImporter.importProject(data: data, fileName: url.lastPathComponent, frameRate: frameRate)
        }.value
    }

    /// Relinks every missing file whose name (`names`: media id to the original file's name) is found in a folder
    /// or the folders in it, ignoring case, with or without its extension. The folder's access (Files app) stays
    /// open until all are done. Report ambiguous matches and any files that need individual review.
    @MainActor
    func relinkMatchingFiles(in folder: URL, names: [UUID: String]) async throws -> [String] {
        try await relinkMatchingFiles(in: folder, names: names, originals: [:])
    }

    @MainActor
    func relinkMatchingFiles(in folder: URL, names: [UUID: String], originals: [UUID: String]) async throws -> [String] {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        let request = rootProject
        let walker = Task.detached(priority: .userInitiated) { try RelinkFolderIndex(folder) }
        let found = try await withTaskCancellationHandler {
            try await walker.value
        } onCancel: {
            walker.cancel()
        }
        try Task.checkCancellation()
        guard !found.stoppedEarly else {
            return ["Couldn't search the whole folder. Choose a smaller folder or use Locate for each missing file."]
        }
        var notes: [String] = []
        let missing = await missingMediaFiles()
        guard rootProject == request, ownsSavedSource() else { throw AppSession.SessionError.unsaved }
        let knownNames = names.merging(originals) { requested, _ in requested }
        let matches = found.matches(missing: missing, names: knownNames, allMedia: request.media)
        // Don't stage a large file or snapshot the project when a name match
        // alone can never approve retaining old censor times or face positions.
        var review = Set<UUID>()
        for tracks in [request.tracks] + request.nested.map(\.tracks) {
            for track in tracks {
                for clip in track.clips where clip.censors?.isEmpty == false || clip.masks.contains(where: \.hasTrackedRedaction) {
                    review.insert(clip.mediaID)
                }
            }
        }
        // Pin all matched files before waiting for the first long copy.
        // One provider URL can refer to a different recording by the next turn.
        let candidates = Array(Set(matches.compactMap { id, match -> URL? in
            guard names[id] != nil, !review.contains(id), case .unique(let url) = match else { return nil }
            return url
        }))
        let selected = await MediaImportStorage.selections(candidates)
        try Task.checkCancellation()
        guard rootProject == request, ownsSavedSource() else { throw AppSession.SessionError.unsaved }
        let revisions = Dictionary(uniqueKeysWithValues: zip(candidates, selected)).compactMapValues { $0 }
        var needsSnapshot = true
        // In name order, so the notes come in an order the user can follow.
        for (id, name) in names.sorted(by: { $0.value.localizedStandardCompare($1.value) == .orderedAscending }) {
            guard !Task.isCancelled, !isGone else { throw CancellationError() }
            guard let match = matches[id], rootProject.mediaItem(id) == request.mediaItem(id) else { continue }
            guard case .unique(let file) = match else {
                notes.append("Ambiguous match for \(name). Use Locate to choose the right file.")
                continue
            }
            if review.contains(id) {
                notes.append("Use Locate for \(name) to review its redactions.")
                continue
            }
            guard let revision = revisions[file] else {
                notes.append("Use Locate for \(name) when the file is available.")
                continue
            }
            if needsSnapshot {
                snapshotBefore("Relink media")
                needsSnapshot = false
            }
            if let changes = await relink(mediaID: id, to: file, automatic: revision) {
                notes.append(contentsOf: changes)
            } else {
                // Gathered here rather than shown one alert after another.
                notes.append(message ?? "\(file.lastPathComponent) couldn't be used for \(name).")
                message = nil
            }
        }
        return notes
    }

    /// The timeline file's contents; for an FCPXMLD package (a folder), its `Info.fcpxml`. Coordinated, so a file
    /// still in iCloud is downloaded first.
    private static func readTimeline(at url: URL) throws -> Data {
        var coordinationError: NSError?
        var result: Result<Data, Error> = .failure(CocoaError(.fileReadUnknown))
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { url in
            result = Result {
                let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                guard isFolder else { return try Data(contentsOf: url) }
                let info = url.appendingPathComponent("Info.fcpxml", isDirectory: false)
                if FileManager.default.fileExists(atPath: info.path) { return try Data(contentsOf: info) }
                // A renamed timeline can still be opened, but never choose
                // between two revisions by directory enumeration order.
                let inside = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil,
                                                                          options: [.skipsHiddenFiles])
                let candidates = inside.filter { $0.pathExtension.lowercased() == "fcpxml" }
                guard let other = candidates.first else {
                    throw EditorCore.ImportError.unreadable("The package has no Info.fcpxml.")
                }
                guard candidates.count == 1 else {
                    throw EditorCore.ImportError.unreadable("This package has several timelines. Choose one FCPXML file.")
                }
                return try Data(contentsOf: other)
            }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }
}

/// The files in a folder and the folders in it, by name, for finding an imported project's footage.
struct RelinkFolderIndex: Sendable {
    /// How deep into folders the search goes, and how many files it looks at: enough for a shoot's card dumps,
    /// without walking a whole drive when the user picks one.
    static let maxDepth = 8
    static let maxFiles = 50_000

    let root: URL
    /// Lower-cased full name ("a001c003.mov") to the files with it.
    private var byName: [String: [URL]] = [:]
    /// Lower-cased name without its extension ("a001c003").
    private var byStem: [String: [URL]] = [:]
    private(set) var stoppedEarly = false

    init(_ root: URL) throws {
        self.root = root
        // Fails for a folder that can't be read at all (no access), rather than finding nothing.
        _ = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        // If a directory is unreadable, a second camera file may be hidden there.
        var failure: Error?
        guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                        options: [.skipsHiddenFiles], errorHandler: { _, error in
            failure = error
            return false
        }) else { throw CocoaError(.fileReadNoPermission) }
        var count = 0
        while let file = walk.nextObject() as? URL {
            try Task.checkCancellation()
            let values = try file.resourceValues(forKeys: Set(keys))
            if values.isDirectory == true, walk.level >= RelinkFolderIndex.maxDepth {
                stoppedEarly = true
                break
            }
            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            count += 1
            if count > RelinkFolderIndex.maxFiles { stoppedEarly = true; break }
            let name = file.lastPathComponent.lowercased()
            byName[name, default: []].append(file)
            byStem[(name as NSString).deletingPathExtension, default: []].append(file)
        }
        if let failure { throw failure }
    }

    enum Match: Equatable {
        case unique(URL)
        case ambiguous
    }

    /// Resolve the whole batch before changing any clip. "A.mov" and "A.mxf"
    /// must not silently adopt the same "A.mov" through an extension fallback.
    func matches(missing: [MediaItem], names: [UUID: String], allMedia: [MediaItem] = []) -> [UUID: Match] {
        guard !stoppedEarly else { return [:] }
        var matches: [UUID: Match] = [:]
        // Locate may have linked one of two takes with the same name earlier.
        // A subsequent folder search must not assign its file to the other one.
        let missingIDs = Set(missing.map(\.id))
        var linkedStems = Set<String>()
        for item in allMedia where item.hasFile && !missingIDs.contains(item.id) {
            for value in [item.name, item.fileName, names[item.id] ?? ""] where !value.isEmpty {
                let name = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                linkedStems.insert(name)
                linkedStems.insert((name as NSString).deletingPathExtension)
            }
        }
        var claims: [URL: [(id: UUID, rank: Int, stored: String)]] = [:]
        for item in missing {
            let stored = item.fileName.lowercased()
            let name = (names[item.id] ?? item.name).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let candidates = [byName[stored], byName[name], stems(stored), stems(name)]
            guard let rank = candidates.firstIndex(where: { $0 != nil }),
                  let files = candidates[rank], let file = files.first else { continue }
            let stem = file.deletingPathExtension().lastPathComponent.lowercased()
            guard files.count == 1, rank == 0 || !linkedStems.contains(stem) else {
                matches[item.id] = .ambiguous
                continue
            }
            claims[file, default: []].append((item.id, min(2, rank), item.fileName))
        }
        for (file, group) in claims {
            guard let best = group.map(\.rank).min() else { continue }
            let winners = group.filter { $0.rank == best }
            // Multiple IDs can deliberately share one exact project filename.
            // Display names or case-folded spelling alone don't prove an alias.
            let aliases = best == 0 && Set(winners.map(\.stored)).count == 1
            for claim in group {
                matches[claim.id] = (winners.count == 1 || aliases) && claim.rank == best ? .unique(file) : .ambiguous
            }
        }
        return matches
    }

    private func stems(_ name: String) -> [URL]? {
        guard !name.isEmpty else { return nil }
        return byStem[name] ?? byStem[(name as NSString).deletingPathExtension]
    }
}
