import EditorCore
import Foundation

/// A project written for another editor (`model.exportForOtherEditor`).
struct OtherEditorExport {
    /// In the temporary folder, to share (AirDrop to a Mac, Files): a zip holding one folder with the file and a
    /// `Media` folder beside it, or without media the file alone.
    let url: URL
    let format: ExchangeFormat
    /// What the other editor won't get (effects, grades, masks, curved keyframes…) and notes on the media (files
    /// missing, kept whole), in plain words for the user.
    let warnings: [String]
    let disclosure: String?
}

// Exporting the timeline for Final Cut Pro, DaVinci Resolve, Premiere Pro or any EDL reader (EditorCore's
// Exchange/), with its media.
extension EditorModel {
    /// Saves, then writes the main timeline (nested sequences as compound clips) as `format`. `includeMedia`:
    /// `.all` (each file whole), `.trimmed` (only the used part of each video and sound, `handle` either side, cut
    /// without re-encoding where possible, the clips moved to match) or `.none` (the file alone; paths in it point
    /// at `Media/` beside it, or at `mediaBaseURL` when given). `progress` gets 0…1 on the main thread. Errors are
    /// `ArchiveFailure` (no space) or `CancellationError`.
    @MainActor
    func exportForOtherEditor(format: ExchangeFormat, includeMedia: ArchiveMediaMode = .all,
                              handle: Time = Time(seconds: 1), mediaBaseURL: URL? = nil,
                              progress: @escaping @MainActor (Double) -> Void = { _ in }) async throws -> OtherEditorExport {
        if !exportOnly { guard ownsSavedSource(), saveNow() else { throw AppSession.SessionError.unsaved } }
        let project = rootProject
        let mediaFolder = store.folder(project.id).appendingPathComponent(ProjectArchive.mediaFolder, isDirectory: true)
        return try await OtherEditorExporter.export(project, mediaFolder: mediaFolder, format: format, media: includeMedia,
                                                    handle: handle, mediaBaseURL: mediaBaseURL) { value in
            Task { @MainActor in progress(value) }
        }
    }
}

/// The work behind `exportForOtherEditor`, off the main thread.
enum OtherEditorExporter {
    // An open share in another window may still need every byte. Only clear
    // older launches once, as for project archives.
    private static let sharingRoot: URL = {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("OtherEditors", isDirectory: true)
        try? files.removeItem(at: root)
        return root
    }()

    // FCPXML uses absolute levels for volume keyframes. Fold an animated track's
    // fader into every clip once, including static neighbours on the same track.
    private static func foldFaders(_ tracks: inout [Track], notes: inout [String]) {
        let ceiling = pow(10.0, 12.0 / 20.0)
        for t in tracks.indices {
            let gain = tracks[t].volume
            guard gain != 1, tracks[t].clips.contains(where: { !$0.keyframes.volume.isEmpty }) else { continue }
            var limited = false
            for c in tracks[t].clips.indices {
                var clip = tracks[t].clips[c]
                clip.volume *= gain
                if clip.volume > ceiling { limited = true }
                for k in clip.keyframes.volume.indices {
                    clip.keyframes.volume[k].value *= gain
                    if clip.keyframes.volume[k].value > ceiling { limited = true }
                }
                tracks[t].clips[c] = clip
            }
            tracks[t].volume = 1
            if limited { notes.append("FCPXML limits volume on \(tracks[t].name) to +12 dB.") }
        }
    }

    static func export(_ original: Project, mediaFolder: URL, format: ExchangeFormat, media: ArchiveMediaMode,
                       handle: Time, mediaBaseURL: URL?,
                       progress: @escaping @Sendable (Double) -> Void) async throws -> OtherEditorExport {
        let files = FileManager.default
        try Task.checkCancellation()
        let folder = sharingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var published = false
        defer { if !published { try? files.removeItem(at: folder) } }
        let scratch = folder.appendingPathComponent(".trims", isDirectory: true)
        try files.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: scratch) }
        var project = original
        var review = ExchangeReview()
        review.prepare(&project, format: format)
        var notes = review.notes

        // 1. For trimmed media, the cut copies; the project's clips move to match them.
        var recordings: [URL: MediaFileIdentity] = [:]
        func recording(_ name: String) async throws -> URL? {
            guard ZipPath.isSafe(name), !name.unicodeScalars.contains("/") else { throw ArchiveFailure.damaged }
            let url = mediaFolder.appendingPathComponent(name, isDirectory: false)
            if recordings[url] != nil { return url }
            guard files.fileExists(atPath: url.path) else { return nil }
            guard let identity = await MediaFileIdentity.read(url) else { throw ArchiveFailure.damaged }
            recordings[url] = identity
            return url
        }
        var exported = project
        var trimmed: [UUID: URL] = [:]
        if media == .trimmed {
            let wanted = project.usedMediaRanges(handle: handle)
            let used = project.usedMediaRanges(handle: .zero)
            var trims: [UUID: MediaTrim] = [:]
            var streams: [UUID: [MediaAudioStream]] = [:]
            var done = 0
            for (id, range) in wanted.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                try Task.checkCancellation()
                defer { done += 1; progress(0.4 * Double(done) / Double(max(1, wanted.count))) }
                guard let item = project.mediaItem(id), !item.fileName.isEmpty else { continue }
                guard let source = try await recording(item.fileName) else { continue }
                let reach = (used[id]?.end ?? range.end) - range.start
                if let cut = try await MediaTrimmer.trim(source, item: item, range: range, mustReach: reach,
                                                         into: scratch, baseName: id.uuidString + "-trim") {
                    trims[id] = MediaTrim(range: TimeRange(start: range.start, duration: cut.duration),
                                          fileName: cut.url.lastPathComponent)
                    trimmed[id] = cut.url
                    streams[id] = cut.streams
                } else {
                    notes.append("\(item.name) couldn't be trimmed without re-encoding, so all of it is included.")
                }
            }
            try Task.checkCancellation()
            exported = project.trimmingMedia(trims)
            MediaTrimmer.updateStreams(streams, in: &exported)
        }

        // 2. The file.
        if format == .fcpxml {
            foldFaders(&exported.tracks, notes: &notes)
            for i in exported.nested.indices {
                foldFaders(&exported.nested[i].tracks, notes: &notes)
            }
        }
        let options = ExchangeOptions(mediaBaseURL: mediaBaseURL)
        let result = ExchangeExporter.export(exported, format: format, options: options)
        let disclosure = review.disclosure(media: media, referencesFiles: !result.media.isEmpty)
        if media == .none {
            let url = folder.appendingPathComponent(result.fileName, isDirectory: false)
            try result.data.write(to: url, options: .atomic)
            try Task.checkCancellation()
            published = true
            progress(1)
            return OtherEditorExport(url: url, format: format, warnings: notes + result.warnings, disclosure: disclosure)
        }

        // 3. The file and its media as one folder in a zip.
        var sources: [UUID: URL] = [:]
        var total: Int64 = Int64(result.data.count)
        for file in result.media where !file.projectFileName.isEmpty {
            let url: URL
            if let cut = trimmed[file.mediaID] { url = cut }
            else if let source = try await recording(file.projectFileName) { url = source }
            else {
                notes.append("The file of \(file.exportedName) is missing; it is left out.")
                continue
            }
            sources[file.mediaID] = url
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let free = values?.volumeAvailableCapacityForImportantUsage, free > 0, free < total + (1 << 20) {
            throw ArchiveFailure.notEnoughSpace(needed: total + (1 << 20))
        }
        let zip = folder.appendingPathComponent(ExchangePackage.folderName(for: result) + ".zip", isDirectory: false)
        let start = media == .trimmed ? 0.4 : 0
        let package = result
        let found = sources, estimate = max(1, total)
        let writer = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            var previous = -1
            try ExchangePackage.writeZip(package, files: found, to: zip, options: options, codec: CompressionZipCodec()) { written in
                let value = min(0.999, start + (1 - start) * Double(written) / Double(estimate))
                guard Int(value * 100) > previous else { return }
                previous = Int(value * 100)
                progress(value)
            }
        }
        try await withTaskCancellationHandler {
            try await writer.value
        } onCancel: {
            writer.cancel()
        }
        for (source, identity) in recordings {
            try Task.checkCancellation()
            guard await MediaFileIdentity.read(source) == identity else { throw ArchiveFailure.recordingChanged }
        }
        try Task.checkCancellation()
        published = true
        progress(1)
        return OtherEditorExport(url: zip, format: format, warnings: notes + result.warnings, disclosure: disclosure)
    }
}
