import EditorCore
import Foundation

/// Exporting with chosen settings: what the export screen calls. Docs: docs/effects-and-keyframes.md, "Export".
extension EditorModel {
    /// The ready-made settings this device can make (ProRes only where it has a ProRes encoder).
    var exportPresets: [ExportPreset] { ExportPreset.all.filter { ExportCapabilities.supports($0.settings.codec) } }
    /// The codecs this device can write.
    var exportCodecs: [ExportCodec] { ExportCapabilities.codecs }
    func canExport(_ codec: ExportCodec) -> Bool { ExportCapabilities.supports(codec) }

    /// The job going on, or the last one (nil before the first export).
    var exportJob: ExportJob? { exporter.job }

    /// The settings worked out for this project (size, frame rate, bitrate, range). Throws `ExportSettingsError`.
    func resolvedExport(_ settings: ExportSettings) throws -> ResolvedExport { try settings.resolved(for: project) }

    /// About how many bytes the file will take; nil when the settings can't be exported (empty range…).
    func exportEstimate(_ settings: ExportSettings) -> Int64? {
        (try? settings.resolved(for: project))?.estimatedFileSize
    }

    func audioExportEstimate(_ settings: AudioExportSettings) -> Int64? {
        (try? settings.resolvedRange(for: project)).map { settings.estimatedFileSize(duration: $0.duration) }
    }

    /// Starts rendering the timeline (or the chosen part) to a video file. The job reports progress, time left
    /// and the file; it fails with a readable message (`state == .failed(message)`) when it can't run, e.g. while
    /// another export is going on. `destination`: where the file goes (the export queue's Exports folder); nil:
    /// the temporary Export folder, which holds the last export only.
    @MainActor
    func export(settings: ExportSettings, to destination: URL? = nil) -> ExportJob {
        let job = ExportJob(kind: .video)
        guard exporter.begin(job) else {
            job.fail(Failure.alreadyExporting)
            return job
        }
        job.start { [weak self] in
            guard let self else { throw CancellationError() }
            guard ExportCapabilities.supports(settings.codec) else { throw ExportError.codecNotSupported(settings.codec) }
            // The media must be open, or the file would come out black and silent.
            await self.open()
            await self.waitForReversedMedia()
            let project = self.rootProject   // the whole project, also while a nested sequence is open
            let resolved = try settings.resolved(for: project)
            // Without burned-in captions: their tracks hidden in what is drawn (ExportSettings.includeCaptions).
            let drawn = settings.includeCaptions ? project : project.hidingCaptions()
            // SDR or HDR as the settings say (an SDR file of an HDR project is tone mapped).
            guard let built = CompositionBuilder.build(drawn, library: self.library, filler: self.filler,
                                                       color: resolved.colorPipeline(for: project)) else {
                throw Failure.nothingToExport
            }
            // The preview doesn't keep playing (and decoding the same files) under the export.
            self.player.pause()
            let url = try destination ?? EditorModel.exportFileURL(for: project.name, fileExtension: resolved.fileExtension)
            var request = ExportFormats.request(built, resolved, to: url)
            // Soft subtitles and chapters, when asked for and the writer takes them (ExportTextTracks.swift).
            request.textTracks = ExportTextTracks.make(settings, project: project, export: resolved)
            // A loudness target: measured first, then gain and a true-peak limiter (EditorModel+Audio.swift).
            if resolved.audio != .none { request.audioFinish = try await self.exportFinish(settings.loudnessTarget, range: resolved.range) }
            return ExportJob.Prepared(request: request, estimatedBytes: resolved.estimatedFileSize)
        }
        return job
    }

    /// Starts rendering the soundtrack alone to an .m4a or .wav.
    @MainActor
    func exportAudio(settings: AudioExportSettings) -> ExportJob {
        let job = ExportJob(kind: .audio)
        guard exporter.begin(job) else {
            job.fail(Failure.alreadyExporting)
            return job
        }
        job.start { [weak self] in
            guard let self else { throw CancellationError() }
            await self.open()
            await self.waitForReversedMedia()
            let project = self.rootProject   // the whole project, also while a nested sequence is open
            let range = try settings.resolvedRange(for: project)
            guard let built = CompositionBuilder.build(project, library: self.library, filler: self.filler) else {
                throw Failure.nothingToExport
            }
            self.player.pause()
            let url = try EditorModel.exportFileURL(for: project.name, fileExtension: settings.format.fileExtension)
            var request = ExportFormats.audioRequest(built, settings.format, range: range, to: url)
            request.audioFinish = try await self.exportFinish(settings.loudnessTarget, range: range)
            return ExportJob.Prepared(request: request, estimatedBytes: settings.estimatedFileSize(duration: range.duration))
        }
        return job
    }

    /// Where an export goes: the temporary folder's Export folder, which holds the last export only (videos are
    /// large, and the system clears the temporary folder only now and then).
    static func exportFileURL(for name: String, fileExtension: String) throws -> URL {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("Export", isDirectory: true)
        try? files.removeItem(at: folder)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(fileName(for: name), isDirectory: false)
            .appendingPathExtension(fileExtension)
    }
}
