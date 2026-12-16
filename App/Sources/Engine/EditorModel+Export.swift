import EditorCore
import Foundation

/// Exporting with chosen settings: what the export screen calls. Docs: docs/effects-and-keyframes.md, "Export".
extension EditorModel {
    @MainActor
    func openForExport() async {
        await open()
        await store.recordingReviews(rootProject.id).prepareIfNeeded()
    }

    /// The ready-made settings this device can make (ProRes only where it has a ProRes encoder).
    var exportPresets: [ExportPreset] { ExportPreset.all.filter { ExportCapabilities.supports($0.settings.codec) } }
    /// The codecs this device can write.
    var exportCodecs: [ExportCodec] { ExportCapabilities.codecs }
    func canExport(_ codec: ExportCodec) -> Bool { ExportCapabilities.supports(codec) }

    /// The job going on, or the last one (nil before the first export).
    var exportJob: ExportJob? { exporter.job }

    /// The settings worked out for this project (size, frame rate, bitrate, range). Throws `ExportSettingsError`.
    func resolvedExport(_ settings: ExportSettings) throws -> ResolvedExport { try settings.resolved(for: rootProject) }

    /// About how many bytes the file will take; nil when the settings can't be exported (empty range…).
    func exportEstimate(_ settings: ExportSettings) -> Int64? {
        (try? settings.resolved(for: rootProject))?.estimatedFileSize
    }

    func audioExportEstimate(_ settings: AudioExportSettings) -> Int64? {
        (try? settings.resolvedRange(for: rootProject)).map { settings.estimatedFileSize(duration: $0.duration) }
    }

    /// Starts rendering the timeline (or the chosen part) to a video file. The job reports progress, time left
    /// and the file; it fails with a readable message (`state == .failed(message)`) when it can't run, e.g. while
    /// another export is going on. `destination`: where the file goes (the export queue's Exports folder); nil:
    /// a temporary file owned by this job.
    @MainActor
    func export(settings: ExportSettings, to destination: URL? = nil) -> ExportJob {
        let job = ExportJob(kind: .video)
        guard exporter.begin(job) else {
            job.fail(Failure.alreadyExporting)
            return job
        }
        let reviewed = rootProject
        job.start { [weak self] in
            guard let self else { throw CancellationError() }
            guard ExportCapabilities.supports(settings.codec) else { throw ExportError.codecNotSupported(settings.codec) }
            // The media must be open, or the file would come out black and silent.
            await self.openForExport()
            await self.waitForReversedMedia()
            let project = self.rootProject.withoutGradePreviews()   // the whole project, also while a nested sequence is open
            let resolved = try settings.resolved(for: project)
            try self.checkReverseSpeech(after: reviewed, range: resolved.range, audio: resolved.audio != .none)
            let textTracks = try ExportTextTracks.make(settings, project: project, export: resolved)
            // Without burned-in captions: their tracks hidden in what is drawn (ExportSettings.includeCaptions).
            let drawn = settings.includeCaptions ? project : project.hidingCaptions()
            let sources = try self.validateExportSources(drawn, range: resolved.range, video: true, audio: resolved.audio != .none)
            // SDR or HDR as the settings say (an SDR file of an HDR project is tone mapped).
            guard let built = CompositionBuilder.build(drawn, library: self.library, filler: self.filler,
                                                       color: resolved.colorPipeline(for: project), exportAudio: sources) else {
                throw Failure.nothingToExport
            }
            // The preview doesn't keep playing (and decoding the same files) under the export.
            self.player.pause()
            let url = try destination ?? job.temporaryURL(for: project.name, fileExtension: resolved.fileExtension)
            var request = ExportFormats.request(built, resolved, to: url)
            request.textTracks = textTracks
            // A loudness target: measured first, then gain and a true-peak limiter (EditorModel+Audio.swift).
            if resolved.audio != .none {
                request.audioFinish = try await self.exportFinish(settings.loudnessTarget, project: project, sources: sources)
            }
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
        let reviewed = rootProject
        job.start { [weak self] in
            guard let self else { throw CancellationError() }
            await self.openForExport()
            await self.waitForReversedMedia()
            let project = self.rootProject   // the whole project, also while a nested sequence is open
            let range = try settings.resolvedRange(for: project)
            try self.checkReverseSpeech(after: reviewed, range: range, audio: true)
            let sources = try self.validateExportSources(project, range: range, video: false, audio: true)
            guard let built = CompositionBuilder.build(project, library: self.library, filler: self.filler,
                                                       exportAudio: sources) else {
                throw Failure.nothingToExport
            }
            self.player.pause()
            let url = try job.temporaryURL(for: project.name, fileExtension: settings.format.fileExtension)
            var request = ExportFormats.audioRequest(built, settings.format, range: range, to: url)
            request.audioFinish = try await self.exportFinish(settings.loudnessTarget, project: project, sources: sources)
            return ExportJob.Prepared(request: request, estimatedBytes: settings.estimatedFileSize(duration: range.duration))
        }
        return job
    }

    /// Opening media or waiting on a reversed copy can outlive the export
    /// prompt. Never reuse consent for a different mix.
    private func checkReverseSpeech(after reviewed: Project, range: TimeRange, audio: Bool) throws {
        guard !exportOnly, audio, reviewed != rootProject,
              ReverseSpeech.first(in: rootProject, range: .range(range)) != nil else { return }
        throw ExportError.failed("The timeline changed. Check the saved Reverse edits and try exporting again.")
    }

    /// A snapshot keeps the edit decisions, but its source files can go offline before the queue reaches it.
    /// The preview can still play a gap. Do not silently publish that gap as the finished movie.
    @discardableResult
    func validateExportSources(_ project: Project, range: TimeRange, video: Bool, audio: Bool) throws -> ExportAudioSources {
        let protectedAudio = project.censoredMediaIDs
        var checked = Set<UUID>()
        var sources = ExportAudioSources(range: range)
        try ExportSources.visit(project, range: range, video: video, audio: audio) { item, clip, needsPicture, needsSound in
            let source = library.entry(item.id)
            let streams = source?.streams.count ?? 0
            let hasSound = clip.playsAllAudioStreams ? streams >= max(1, item.audioStreamCount) : clip.audioStreamIndex < streams
            // Relink and undo preserve the media ID while its backing file changes. A previously
            // opened track is not proof that the original requested by this snapshot is ready.
            if !checked.contains(item.id) {
                let url = library.url(item)
                guard item.kind == .image || source?.asset.url.standardizedFileURL == url.standardizedFileURL else {
                    throw ExportError.failed("“\(item.name)” is not open for this edit. Reopen the project and export again.")
                }
                guard !item.fileName.isEmpty, FileManager.default.isReadableFile(atPath: url.path) else {
                    throw ExportError.failed("Couldn’t read “\(item.name)”. Restore the original media or relink and export again.")
                }
                if item.kind == .image, !library.pictureRevisions.matches(url, named: item.fileName) {
                    throw ExportError.failed("Couldn’t verify “\(item.name)”. Reopen the project and review the picture before exporting.")
                }
                checked.insert(item.id)
            }
            // Same count, different mic. Live edits without any known IDs
            // still follow the original index rules for legacy recordings.
            if needsSound, let source,
               exportOnly || protectedAudio.contains(item.id) || item.audioStreams?.contains(where: { $0.trackID != 0 }) == true,
               !source.matchesCensorTracks(of: item) {
                if protectedAudio.contains(item.id) {
                    throw ExportError.failed("The audio tracks in “\(item.name)” changed. Restore the original recording and reopen the project to keep censored words hidden.")
                }
                throw ExportError.failed("The audio tracks in “\(item.name)” changed. Restore the original file or check the tracks and export again.")
            }
            // Missing reversed copies intentionally step through held pictures and
            // omit audio in the preview. Never use that fallback for finished media.
            let copy = clip.reversed && !clip.freeze ? library.reversed.entry(item.id) : nil
            if clip.reversed, !clip.freeze {
                let selected = clip.audioStreams(of: streams)
                guard !needsPicture || copy?.video != nil,
                      !needsSound || (!selected.isEmpty && selected.allSatisfy({ copy?.audio(stream: $0) != nil })) else {
                    throw ExportError.failed("Couldn’t prepare “\(item.name)” for reverse playback. Try exporting again.")
                }
            }
            guard !needsPicture || item.kind == .image || source?.video != nil,
                  !needsSound || hasSound else {
                throw ExportError.failed("Couldn’t read “\(item.name)”. Restore the original media or relink and export again.")
            }
            if needsPicture, item.kind == .video, clip.masks.contains(where: \.hasTrackedRedaction), let source {
                try sources.includeRedaction(clip, item: item, source: source, reverse: copy)
            }
            if needsSound, let source {
                try sources.include(clip, item: item, source: source, reverse: copy)
            }
        }
        let required = RecordingReviews.required(project, range: range, video: video, audio: audio)
        try store.recordingReviews(rootProject.id).require(required) { source in
            guard let loaded = library.entry(source.media)?.fileIdentity,
                  source.current(in: library.folder) == loaded else { return nil }
            return loaded.renderToken
        }
        return sources
    }
}
