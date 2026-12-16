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
            let project = self.rootProject.withoutGradePreviews()   // the whole project, also while a nested sequence is open
            let resolved = try settings.resolved(for: project)
            // Without burned-in captions: their tracks hidden in what is drawn (ExportSettings.includeCaptions).
            let drawn = settings.includeCaptions ? project : project.hidingCaptions()
            try self.validateExportSources(drawn, range: resolved.range, video: true, audio: resolved.audio != .none)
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
            if resolved.audio != .none { request.audioFinish = try await self.exportFinish(settings.loudnessTarget, project: project, range: resolved.range) }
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
            try self.validateExportSources(project, range: range, video: false, audio: true)
            guard let built = CompositionBuilder.build(project, library: self.library, filler: self.filler) else {
                throw Failure.nothingToExport
            }
            self.player.pause()
            let url = try EditorModel.exportFileURL(for: project.name, fileExtension: settings.format.fileExtension)
            var request = ExportFormats.audioRequest(built, settings.format, range: range, to: url)
            request.audioFinish = try await self.exportFinish(settings.loudnessTarget, project: project, range: range)
            return ExportJob.Prepared(request: request, estimatedBytes: settings.estimatedFileSize(duration: range.duration))
        }
        return job
    }

    /// A snapshot keeps the edit decisions, but its source files can go offline before the queue reaches it.
    /// The preview can still play a gap. Do not silently publish that gap as the finished movie.
    func validateExportSources(_ project: Project, range: TimeRange, video: Bool, audio: Bool) throws {
        let flat = project.flattenedForPlayback()
        let protectedAudio = project.censoredMediaIDs
        var checked = Set<UUID>()
        let partial = range.start > .zero || range.end < flat.duration
        for (index, track) in flat.tracks.enumerated() {
            let picture = video && track.kind == .video && !track.hidden
            // A send may still feed the mix when the track's main output is muted.
            let audible = audio && !flat.mixPaths(for: track).isEmpty
            guard picture || audible else { continue }
            // The compositor and audio mix extend both clips across the played window.
            // A still or short export on either side of a cut can depend on both files.
            var transitionClips = Set<UUID>()
            if partial {
                for transition in flat.playedTransitions(trackIndex: index) where transition.window.overlaps(range) {
                    transitionClips.insert(transition.outgoing.id)
                    transitionClips.insert(transition.incoming.id)
                }
            }
            for clip in track.clips where clip.isEnabled && (clip.range.overlaps(range) || transitionClips.contains(clip.id)) {
                guard let item = project.mediaItem(clip.mediaID), item.hasFile else { continue }
                let needsPicture = picture && (item.kind == .video || item.kind == .image)
                let needsSound = audible && !clip.muted && flat.playsOwnSound(clip)
                    && (clip.volume > 0 || clip.keyframes.volume.contains { $0.value > 0 })
                guard needsPicture || needsSound else { continue }
                // Pictures hold the edge frame. Sound past either end of its file is
                // silence, so an audio-only handle there needs no source.
                if !needsPicture, !clip.range.overlaps(range) {
                    let first = clip.timelineTime(atSource: clip.reversed ? item.duration : .zero)
                    let last = clip.timelineTime(atSource: clip.reversed ? .zero : item.duration)
                    guard TimeRange(start: first, end: last).overlaps(range) else { continue }
                }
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
                    checked.insert(item.id)
                }
                // A queued snapshot can reopen the same URL days later with the
                // same stream count but a different microphone at this index.
                if needsSound, exportOnly || protectedAudio.contains(item.id), let source,
                   !item.matchesAudioTrackIDs(source.streams.lazy.map { Int($0.trackID) }) {
                    if protectedAudio.contains(item.id) {
                        throw ExportError.failed("The audio tracks in “\(item.name)” changed. Restore the original recording and reopen the project to keep censored words hidden.")
                    }
                    throw ExportError.failed("The audio tracks in “\(item.name)” changed. Restore the original file or check the tracks and queue a new export.")
                }
                // Missing reversed copies intentionally step through held pictures and
                // omit audio in the preview. Never use that fallback for finished media.
                if clip.reversed, !clip.freeze {
                    let copy = library.reversed.entry(item.id)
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
            }
        }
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
