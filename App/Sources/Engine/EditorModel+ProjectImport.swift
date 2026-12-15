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
    /// open until all are done. Returns notes for the user: clips changed to fit a file, files that couldn't be
    /// used, names several files matched. How many were linked is `names.count` minus what is still unlinked.
    @MainActor
    func relinkMatchingFiles(in folder: URL, names: [UUID: String]) async throws -> [String] {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        snapshotBefore("Relink media")
        let found = try await Task.detached(priority: .userInitiated) {
            try FolderIndex(folder)
        }.value
        var notes: [String] = []
        // In name order, so the notes come in an order the user can follow.
        for (id, name) in names.sorted(by: { $0.value.localizedStandardCompare($1.value) == .orderedAscending }) {
            guard let item = project.mediaItem(id), item.fileName.isEmpty else { continue }
            let matches = found.files(named: name)
            guard let file = matches.first else { continue }
            if matches.count > 1 {
                notes.append("Several files are named \(name); used \(found.relativePath(file)).")
            }
            if let changes = await relink(mediaID: id, to: file) {
                notes.append(contentsOf: changes)
            } else {
                // Gathered here rather than shown one alert after another.
                notes.append(message ?? "\(file.lastPathComponent) couldn't be used for \(name).")
                message = nil
            }
        }
        if found.stoppedEarly {
            notes.append("The folder has too many files to search all of them; choose the folder the footage is in.")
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
                // A package renamed by hand: any FCPXML at its top.
                let inside = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
                guard let other = inside.first(where: { $0.pathExtension.lowercased() == "fcpxml" }) else {
                    throw EditorCore.ImportError.unreadable("The package has no Info.fcpxml.")
                }
                return try Data(contentsOf: other)
            }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }
}

/// The files in a folder and the folders in it, by name, for finding an imported project's footage.
private struct FolderIndex: Sendable {
    /// How deep into folders the search goes, and how many files it looks at: enough for a shoot's card dumps,
    /// without walking a whole drive when the user picks one.
    static let maxDepth = 8
    static let maxFiles = 50_000

    let root: URL
    /// Lower-cased full name ("a001c003.mov") to the files with it, shallowest first.
    private var byName: [String: [URL]] = [:]
    /// Lower-cased name without its extension ("a001c003").
    private var byStem: [String: [URL]] = [:]
    private(set) var stoppedEarly = false

    init(_ root: URL) throws {
        self.root = root
        // Fails for a folder that can't be read at all (no access), rather than finding nothing.
        _ = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let keys: [URLResourceKey] = [.isRegularFileKey]
        guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                        options: [.skipsHiddenFiles], errorHandler: { _, _ in true })
        else { return }
        var count = 0
        while let file = walk.nextObject() as? URL {
            if walk.level >= FolderIndex.maxDepth { walk.skipDescendants() }
            guard (try? file.resourceValues(forKeys: Set(keys)))?.isRegularFile == true else { continue }
            count += 1
            if count > FolderIndex.maxFiles { stoppedEarly = true; break }
            let name = file.lastPathComponent.lowercased()
            byName[name, default: []].append(file)
            byStem[(name as NSString).deletingPathExtension, default: []].append(file)
        }
        // The enumerator goes folder by folder, not level by level: shallowest first, then by path.
        let order: (URL, URL) -> Bool = { a, b in
            let da = a.pathComponents.count, db = b.pathComponents.count
            return da != db ? da < db : a.path.localizedStandardCompare(b.path) == .orderedAscending
        }
        byName = byName.mapValues { $0.sorted(by: order) }
        byStem = byStem.mapValues { $0.sorted(by: order) }
    }

    /// The files that match a name: the same full name first; otherwise the same name without the extension
    /// (a project that names "A001C003" or "A001C003.MXF" finds "a001c003.mov").
    func files(named name: String) -> [URL] {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !wanted.isEmpty else { return [] }
        if let exact = byName[wanted] { return exact }
        let stem = (wanted as NSString).deletingPathExtension
        return byStem[stem] ?? byStem[wanted] ?? []
    }

    /// The file's place under the chosen folder, for notes.
    func relativePath(_ file: URL) -> String {
        let base = root.standardizedFileURL.pathComponents, path = file.standardizedFileURL.pathComponents
        guard path.starts(with: base) else { return file.lastPathComponent }
        return path.dropFirst(base.count).joined(separator: "/")
    }
}
