import Darwin
import EditorCore
import Foundation
import UniformTypeIdentifiers

/// What goes in an archive (`AppSession.exportArchive`, `model.exportArchive`).
struct ArchiveOptions: Hashable {
    /// All media, only the used parts (`handle` either side), or none.
    var media: ArchiveMediaMode = .all
    var handle: Time = Time(seconds: 1)

    init(media: ArchiveMediaMode = .all, handle: Time = Time(seconds: 1)) {
        self.media = media
        self.handle = handle
    }
}

/// A finished archive: the file (in the app's temporary folder, to share or move), what it holds, and notes for
/// the user (files that were missing, media kept whole because it couldn't be trimmed).
struct ArchiveExport {
    let url: URL
    let manifest: ArchiveManifest
    let notes: [String]
    var publishedToken: String?
}

/// An archive opened as a new project.
struct ArchiveImport {
    let projectID: UUID
    let name: String
    /// Media whose files weren't in the archive: relink them (`model.relinkMatchingFiles`, `model.relink`).
    let unlinked: [MediaItem]
    let notes: [String]
}

enum ArchiveFailure: LocalizedError, Equatable {
    case notAnArchive
    case newerApp
    case damaged
    case notEnoughSpace(needed: Int64)
    case nothingToShare
    case recordingChanged, archiveChanged

    var errorDescription: String? {
        switch self {
        case .notAnArchive: return "This isn't a Destinova Studio project file."
        case .newerApp: return "This project was made with a newer version of Destinova Studio. Update the app to open it."
        case .damaged: return "This project file is damaged and can't be opened."
        case .notEnoughSpace(let needed):
            let size = ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)
            return "There isn't enough free space: about \(size) is needed."
        case .archiveChanged: return "The selected archive changed. Choose it again in Files."
        case .recordingChanged: return "A recording changed during export. Check the project’s media and try again."
        case .nothingToShare: return "That project is no longer on this device."
        }
    }
}

/// Packs a project folder into a `.destinova` file and unpacks one as a new project (EditorCore's
/// ProjectArchive.swift has the format). Runs off the main thread; nothing here touches the screens.
enum ProjectArchiver {
    /// The archive's file type, as App/project.yml exports it: for share sheets, `fileImporter` and drops.
    static let contentType = UTType(exportedAs: ProjectArchive.typeIdentifier, conformingTo: .data)

    static var creator: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        return "Destinova Studio \(version) (iOS)"
    }

    // ZIP progress arrives for every MiB. Report each displayed percent once
    // instead of scheduling thousands of main actor tasks for a long recording.
    // Reserve 100% for the atomic publication at the end of the operation.
    private static func updates(_ progress: @escaping @Sendable (Double) -> Void) -> (Double) -> Void {
        var previous = -1
        return { fraction in
            let value = min(fraction, 0.999)
            let percent = Int(value * 100)
            guard percent > previous, !Task.isCancelled else { return }
            previous = percent
            progress(value)
        }
    }

    // MARK: Export

    /// Writes `project` (as saved in `folder`) into a new archive at `url`, replacing what is there. `progress`
    /// gets 0…1, from any thread.
    static func export(_ project: Project, from folder: URL, to url: URL, options: ArchiveOptions,
                       progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> ArchiveExport {
        try Task.checkCancellation()
        let files = FileManager.default
        let mediaFolder = folder.appendingPathComponent(ProjectArchive.mediaFolder, isDirectory: true)
        let scratch = files.temporaryDirectory.appendingPathComponent("Archive-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: scratch) }
        var notes: [String] = []
        let update = updates(progress)

        // 1. Which files, and for a trimmed archive the trimmed copies.
        var archived = project
        var trimmedFiles: [UUID: URL] = [:]
        var trims: [UUID: MediaTrim] = [:]
        var recordings: [URL: MediaFileIdentity] = [:]

        // A ZIP checksum is valid even for a mixture of bytes from before and
        // after a replacement in Files. Track each original through publication.
        func recording(_ name: String) async throws -> URL? {
            guard ZipPath.isSafe(name), !name.unicodeScalars.contains("/"), !name.hasPrefix(".") else {
                throw ArchiveFailure.damaged
            }
            let url = mediaFolder.appendingPathComponent(name, isDirectory: false)
            if recordings[url] != nil { return url }
            guard files.fileExists(atPath: url.path) else { return nil }
            guard let identity = await MediaFileIdentity.read(url) else { throw ArchiveFailure.damaged }
            recordings[url] = identity
            return url
        }

        if options.media == .trimmed {
            let wanted = project.usedMediaRanges(handle: options.handle)
            let used = project.usedMediaRanges(handle: .zero)
            var streams: [UUID: [MediaAudioStream]] = [:]
            // Reserve even offline originals. A generated trim must never
            // silently replace another recording when this project reopens.
            // The export session chooses the extension after probing the file.
            var reserved = Set(project.media.map { ($0.fileName as NSString).deletingPathExtension.uppercased() })
            var done = 0
            for (id, range) in wanted.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                try Task.checkCancellation()
                defer { done += 1; update(0.3 * Double(done) / Double(max(1, wanted.count))) }
                guard let item = project.mediaItem(id), !item.fileName.isEmpty else { continue }
                guard let source = try await recording(item.fileName) else { continue }
                let reach = (used[id]?.end ?? range.end) - range.start
                let stem = id.uuidString + "-trim"
                var name = stem
                var suffix = 2
                while !reserved.insert(name.uppercased()).inserted {
                    name = "\(stem)-\(suffix)"
                    suffix += 1
                }
                if let cut = try await MediaTrimmer.trim(source, item: item, range: range, mustReach: reach,
                                                         into: scratch, baseName: name) {
                    trims[id] = MediaTrim(range: TimeRange(start: range.start, duration: cut.duration),
                                          fileName: cut.url.lastPathComponent)
                    trimmedFiles[id] = cut.url
                    streams[id] = cut.streams
                } else {
                    notes.append("\(item.name) couldn't be trimmed without re-encoding, so all of it is included.")
                }
            }
            archived = project.trimmingMedia(trims)
            MediaTrimmer.updateStreams(streams, in: &archived)
            // A reversed word can contain speech beyond the trim. Only report a
            // change when the retained edit actually became a mute in this copy.
            for (before, after) in zip(project.everyClip, archived.everyClip) {
                guard let range = trims[before.mediaID]?.range, let edits = before.censors,
                      let saved = after.censors else { continue }
                let kept = edits.filter { $0.source.overlaps(range) }
                if zip(kept, saved).contains(where: { $0.0.sound == .reverse && $0.1.sound == .mute }) {
                    notes.append("Reversed words cut by the archive boundaries were muted in this copy.")
                    break
                }
            }
        }

        // 2. The media files, with their manifest entries.
        var mediaFiles: [(path: String, url: URL)] = []
        var manifestMedia: [ArchivedMedia] = []
        var included: [String: URL] = [:]
        for item in archived.media where item.hasFile {
            try Task.checkCancellation()
            var entry = ArchivedMedia(mediaID: item.id, fileName: "",
                                      originalFileName: project.mediaItem(item.id)?.fileName ?? item.fileName,
                                      sourceOffset: trims[item.id]?.range.start ?? .zero, duration: item.duration,
                                      byteCount: 0)
            defer { manifestMedia.append(entry) }
            guard options.media != .none else { continue }
            let file: URL
            if let trimmed = trimmedFiles[item.id] {
                file = trimmed
            } else if !item.fileName.isEmpty, let original = try await recording(item.fileName) {
                file = original
            } else {
                notes.append("The file of \(item.name) is missing; it is left out.")
                continue
            }
            let path = ProjectArchive.mediaPath(item.fileName)
            entry.fileName = item.fileName
            if let previous = included[path] {
                // Multiple media IDs can refer to the same physical file. List
                // every reference, but store and count its bytes only once.
                guard previous == file else { throw ArchiveFailure.damaged }
                continue
            }
            included[path] = file
            entry.byteCount = byteCount(of: file)
            mediaFiles.append((path, file))
        }

        // 3. The side files (thumbnail, LUTs, transcripts, analyses), fitted to trimmed media.
        let side = try sideFiles(of: folder, project: project, archived: archived, trims: trims)

        let manifest = ArchiveManifest(creator: creator, project: archived, mediaMode: options.media,
                                       handle: options.media == .trimmed ? options.handle : .zero, media: manifestMedia)
        var total: Int64 = 0
        for file in mediaFiles { total += byteCount(of: file.url) }
        for file in side {
            if let data = file.data { total += Int64(data.count) }
            if let url = file.url { total += byteCount(of: url) }
        }
        try checkSpace(total + (1 << 20), at: url.deletingLastPathComponent())

        // 4. The zip: written beside its place and moved there when whole.
        let partial = url.deletingLastPathComponent().appendingPathComponent(".partial-" + UUID().uuidString)
        let start = options.media == .trimmed ? 0.3 : 0
        do {
            // This nonisolated async function already runs off the main actor.
            // Keep the caller's task, including cancellation during the final file.
            do {
                let writer = try ZipWriter(url: partial, codec: CompressionZipCodec())
                writer.progress = { written in
                    update(start + (1 - start) * min(1, Double(written) / Double(max(1, total))))
                }
                try writer.add(path: ProjectArchive.manifestPath, data: manifest.encoded())
                try writer.add(path: ProjectArchive.projectPath, data: ProjectFile.encode(archived))
                for file in side {
                    try Task.checkCancellation()
                    if let data = file.data {
                        try writer.add(path: file.path, data: data)
                    } else if let source = file.url {
                        // Large LUTs or analysis files can be streamed just like media.
                        if byteCount(of: source) > (4 << 20) {
                            try writer.add(path: file.path, file: source)
                        } else {
                            try writer.add(path: file.path, data: Data(contentsOf: source))
                        }
                    }
                }
                for file in mediaFiles {
                    try Task.checkCancellation()
                    try writer.add(path: file.path, file: file.url)
                }
                try Task.checkCancellation()
                try writer.finish()
            }
            for (source, identity) in recordings {
                try Task.checkCancellation()
                guard await MediaFileIdentity.read(source) == identity else { throw ArchiveFailure.recordingChanged }
            }
            try Task.checkCancellation()
            // Both files are siblings. POSIX rename replaces files atomically and
            // never removes a directory or leaves a gap on a failed replacement.
            guard rename(partial.path, url.path) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch {
            try? files.removeItem(at: partial)
            throw error
        }
        progress(1)
        return ArchiveExport(url: url, manifest: manifest, notes: notes)
    }

    /// The Files picker or another window can still be reading an older export.
    /// Clear earlier launches once, off the main actor, never an active share.
    private static let sharingRoot: URL = {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("Archives", isDirectory: true)
        try? files.removeItem(at: root)
        return root
    }()

    static func temporaryURL(for projectName: String) throws -> URL {
        let folder = sharingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(ProjectArchive.fileName(for: projectName), isDirectory: false)
    }

    static func forSharing(_ project: Project, from folder: URL, options: ArchiveOptions,
                           progress: @escaping @Sendable (Double) -> Void) async throws -> ArchiveExport {
        try Task.checkCancellation()
        let url = try temporaryURL(for: project.name)
        do {
            return try await export(project, from: folder, to: url, options: options, progress: progress)
        } catch {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            throw error
        }
    }

    private struct SideFile {
        var path: String
        var url: URL?
        var data: Data?
    }

    private static func sideFiles(of folder: URL, project: Project, archived: Project,
                                  trims: [UUID: MediaTrim]) throws -> [SideFile] {
        let files = FileManager.default
        let kept = Set(archived.media.map(\.id))
        let unchanged = kept.subtracting(trims.keys)
        let validHighlights = Set(unchanged.map(HighlightLibrary.fileName))
        let validScenes = Set(unchanged.map(SceneLibrary.fileName))
        var out: [SideFile] = []
        var transcriptIDs = Set<UUID>()
        let root = folder.standardizedFileURL.resolvingSymlinksInPath().path
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey]
        guard let walker = files.enumerator(at: folder, includingPropertiesForKeys: keys) else { return [] }
        for case let url as URL in walker {
            try Task.checkCancellation()
            let full = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard full.hasPrefix(root + "/") else { continue }
            let relative = String(full.dropFirst(root.count + 1))
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true {
                // Media is chosen by the project, and caches and versions stay: not even walked through.
                if !relative.contains("/"), !ProjectArchive.sideFolders.contains(relative) { walker.skipDescendants() }
                continue
            }
            guard values?.isRegularFile == true else { continue }
            guard ProjectArchive.includes(relative) else { continue }
            // A cover from an older app may be an uncensored source still.
            // The receiving editor can regenerate it after reviewing the media.
            if relative == ProjectArchive.thumbnailPath, project.requiresMaskedCover { continue }
            let folderName = relative.split(separator: "/").first.map(String.init) ?? ""
            // Transcripts and analyses are in their file's time: moved for trimmed files, left out for media that
            // isn't in the archive's project.
            if folderName == "Transcripts" {
                // Share only a retained recording's active sidecar. Backups,
                // rejected edits and nested copies may contain private words.
                guard relative == "Transcripts/" + url.lastPathComponent,
                      let id = StoredTranscript.fileID(url.lastPathComponent), kept.contains(id) else { continue }
                let data = try Data(contentsOf: url)
                guard let record = try? JSONDecoder().decode(StoredTranscript.self, from: data),
                      record.value.mediaID == id,
                      record.source == nil || record.source == project.mediaItem(id)?.fileName else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                guard !record.value.words.isEmpty else { continue }
                let path = "Transcripts/" + id.uuidString + ".json"
                guard transcriptIDs.insert(id).inserted else { throw CocoaError(.fileReadCorruptFile) }
                if let trim = trims[id] {
                    let transcript = record.value.trimmed(to: trim.range)
                    guard !transcript.words.isEmpty else { continue }
                    let cut = try StoredTranscript(transcript, streams: record.streams, confirmed: record.confirmed,
                                                   source: trim.fileName)
                    out.append(SideFile(path: path, data: try cut.encoded()))
                } else {
                    out.append(SideFile(path: path, data: data))
                }
                continue
            } else if folderName == StabilizationLibrary.folderName, url.pathExtension == "json",
                      url.lastPathComponent.hasPrefix("highlights-") {
                // Per-second signals belong to the old file. Recompute after import.
                guard validHighlights.contains(url.lastPathComponent) else { continue }
            } else if folderName == StabilizationLibrary.folderName, url.pathExtension == "json",
                      url.lastPathComponent.hasPrefix("scenes-") {
                // A signal for the original file can appear to cover a cut file
                // while all its samples still refer to the old start time.
                guard validScenes.contains(url.lastPathComponent) else { continue }
            } else if folderName == StabilizationLibrary.folderName, url.pathExtension == "motion",
                      let data = try? Data(contentsOf: url), let analysis = try? MotionAnalysis.decode(data) {
                guard kept.contains(analysis.mediaID) else { continue }
                if let trim = trims[analysis.mediaID] {
                    guard let cut = analysis.trimmed(to: trim.range) else { continue }
                    out.append(SideFile(path: relative, data: try cut.encoded()))
                    continue
                }
            }
            out.append(SideFile(path: relative, url: url))
        }
        return out.sorted { $0.path < $1.path }
    }

    // MARK: Import

    private static func checkedReader(_ url: URL) throws -> ZipReader {
        let reader = try ZipReader(url: url, codec: CompressionZipCodec())
        var paths: Set<String> = []
        for entry in reader.entries where !entry.isDirectory {
            try Task.checkCancellation()
            // ZipReader validates the byte ranges. A project must also have one
            // unambiguous entry per destination, including the two JSON files.
            guard paths.insert(entry.path).inserted else { throw ArchiveFailure.damaged }
        }
        return reader
    }

    /// Only the manifest: what an archive holds, without unpacking it.
    static func readManifest(_ url: URL) throws -> ArchiveManifest {
        do {
            let reader = try checkedReader(url)
            guard let entry = reader.entry(ProjectArchive.manifestPath) else { throw ArchiveFailure.notAnArchive }
            return try ArchiveManifest.decode(reader.data(entry))
        } catch {
            throw failure(error)
        }
    }

    /// Unpacks an archive as a new project folder in `root` (the store's projects folder), with a new id. Made in
    /// a temporary directory and then given its name, so a half-unpacked project is never listed. Call it off the
    /// main thread. The caller reloads the store.
    static func unpack(_ url: URL, intoProjectsFolder root: URL, newID: UUID = UUID(),
                       expected: MediaFileIdentity? = nil,
                       progress: @escaping @Sendable (Double) -> Void = { _ in }) throws -> ArchiveImport {
        let files = FileManager.default
        do {
            try Task.checkCancellation()
            let original = MediaFileIdentity.readOnWorker(url)
            if let expected, expected != original { throw ArchiveFailure.archiveChanged }
            let reader = try checkedReader(url)
            guard let manifestEntry = reader.entry(ProjectArchive.manifestPath),
                  let projectEntry = reader.entry(ProjectArchive.projectPath) else { throw ArchiveFailure.notAnArchive }
            _ = try ArchiveManifest.decode(reader.data(manifestEntry))
            let project = try ProjectFile.decode(reader.data(projectEntry))

            let mediaIDs = Set(project.media.map(\.id))
            let wanted = reader.entries.filter { entry in
                guard !entry.isDirectory, let parts = try? ZipPath.components(entry.path) else { return false }
                if parts.count == 2, parts[0] == ProjectArchive.mediaFolder { return !parts[1].hasPrefix(".") }
                if parts.first == "Transcripts" {
                    guard parts.count == 2, let id = StoredTranscript.fileID(parts[1]) else { return false }
                    return mediaIDs.contains(id)
                }
                return ProjectArchive.includes(entry.path)
            }
            var total: UInt64 = 0
            for entry in wanted {
                guard entry.uncompressedSize <= UInt64(Int64.max) - (1 << 20) - total else {
                    throw ArchiveFailure.damaged
                }
                total += entry.uncompressedSize
            }
            try checkSpace(Int64(total) + (1 << 20), at: root)
            try Task.checkCancellation()
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            // If iOS stops the app during extraction, partial media should be
            // reclaimable temporary data, never hidden gigabytes in Documents.
            let scratch = try files.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                        appropriateFor: root, create: true)
            defer { try? files.removeItem(at: scratch) }
            let making = scratch.appendingPathComponent(newID.uuidString, isDirectory: true)
            try files.createDirectory(at: making, withIntermediateDirectories: false)
            try files.createDirectory(at: making.appendingPathComponent(ProjectArchive.mediaFolder, isDirectory: true),
                                      withIntermediateDirectories: true)
            let update = updates(progress)
            var done: UInt64 = 0
            var present: Set<String> = []
            for entry in wanted {
                try Task.checkCancellation()
                let parts = try ZipPath.components(entry.path)
                // Use raw separators too. A combining mark can hide a slash
                // from a split on Swift Characters, but not from the filesystem.
                guard parts.allSatisfy({ !$0.unicodeScalars.contains("/") }) else { throw ArchiveFailure.damaged }
                // Normalise UUID case for older archives before checking aliases.
                let transcriptID = parts.first == "Transcripts" ? StoredTranscript.fileID(parts[1]) : nil
                let names = transcriptID.map { ["Transcripts", $0.uuidString + ".json"] } ?? parts
                let target = names.reduce(making) { $0.appendingPathComponent($1) }
                // Check the real volume, including case and Unicode aliases.
                guard !files.fileExists(atPath: target.path) else { throw ArchiveFailure.damaged }
                try reader.extract(entry, to: target) { update(Double(done + $0) / Double(max(1, total))) }
                if let id = transcriptID {
                    let record = try JSONDecoder().decode(StoredTranscript.self, from: Data(contentsOf: target))
                    guard record.value.mediaID == id,
                          record.source == nil || record.source == project.mediaItem(id)?.fileName else {
                        throw ArchiveFailure.damaged
                    }
                }
                done += entry.uncompressedSize
                if parts.count == 2, parts[0] == ProjectArchive.mediaFolder { present.insert(parts[1]) }
            }
            try Task.checkCancellation()
            let (prepared, newlyOffline) = ProjectArchive.prepareImport(project, newID: newID, present: present)
            // Include files already offline in the source project in the receipt.
            // Only newly unlinked recordings need their transcript binding reset.
            let unlinked = newlyOffline + project.unlinkedMedia
            try bindOfflineTranscripts(newlyOffline, in: making)
            try ProjectStore.write(ProjectFile.encode(prepared),
                                   to: making.appendingPathComponent("project.json", isDirectory: false))
            try Task.checkCancellation()
            // Publish once, on the same volume. An existing destination (even
            // an empty directory) must win the race with this import.
            let target = root.appendingPathComponent(newID.uuidString, isDirectory: true)
            if let original, MediaFileIdentity.readOnWorker(url) != original { throw ArchiveFailure.archiveChanged }
            guard renamex_np(making.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
                let code = errno
                if code == EEXIST { throw CocoaError(.fileWriteFileExists) }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            progress(1)
            var notes: [String] = []
            if !unlinked.isEmpty {
                notes.append(unlinked.count == 1 ? "1 media file wasn't in the archive: relink it to use it."
                             : "\(unlinked.count) media files weren't in the archive: relink them to use them.")
            }
            return ArchiveImport(projectID: newID, name: prepared.name, unlinked: unlinked, notes: notes)
        } catch {
            throw failure(error)
        }
    }

    // MARK: Helpers

    /// Missing media and project-only archives keep their words. Only clear the
    /// file binding when prepareImport unlinked that exact recording.
    private static func bindOfflineTranscripts(_ unlinked: [MediaItem], in folder: URL) throws {
        let transcripts = folder.appendingPathComponent("Transcripts", isDirectory: true)
        for item in unlinked {
            try Task.checkCancellation()
            let url = transcripts.appendingPathComponent(item.id.uuidString + ".json")
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let data = try Data(contentsOf: url)
            guard let record = try? JSONDecoder().decode(StoredTranscript.self, from: data),
                  record.value.mediaID == item.id, record.source == item.fileName else { continue }
            let offline = try StoredTranscript(record.value, streams: record.streams, confirmed: record.confirmed,
                                               source: "")
            try offline.encoded().write(to: url, options: .atomic)
        }
    }

    /// Errors as the user can read them; cancellation and disk errors as they are.
    static func failure(_ error: Error) -> Error {
        switch error {
        case is ArchiveFailure, is CancellationError, is CocoaError: return error
        case ArchiveManifest.Failure.notAnArchive: return ArchiveFailure.notAnArchive
        case ArchiveManifest.Failure.newerFormat, ProjectFile.Failure.newerFormat: return ArchiveFailure.newerApp
        case ZipError.notAZip: return ArchiveFailure.notAnArchive
        case is ZipError, is DecodingError: return ArchiveFailure.damaged
        default: return error
        }
    }

    /// The file's exact size (not the disk space it takes).
    private static func byteCount(of url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    }

    private static func checkSpace(_ needed: Int64, at folder: URL) throws {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let free = values?.volumeAvailableCapacityForImportantUsage, free > 0, free < needed {
            throw ArchiveFailure.notEnoughSpace(needed: needed)
        }
    }
}
