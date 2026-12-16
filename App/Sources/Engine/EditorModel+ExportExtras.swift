import AVFoundation
import EditorCore
import Foundation
import Photos

/// Stills, animated pictures, subtitle files and chapters: what the export screen calls besides video and sound.
/// Docs: docs/effects-and-keyframes.md, "Stills, GIFs, subtitles and chapters".
extension EditorModel {
    // MARK: Stills

    /// The still formats this device can write (HEIC needs a HEVC encoder).
    var stillFormats: [StillImageFormat] { StillImageFormat.allCases.filter(StillRenderer.canWrite) }

    /// The frame at a time of the open timeline (default: the playhead) as a picture, with every effect, at the
    /// project's size or the chosen one. Gives the file (in the temporary Stills folder, replaced by the next
    /// still export); share it, or `saveImagesToPhotos([url])`.
    @MainActor
    func exportStill(at time: Time? = nil, settings: StillExportSettings = StillExportSettings()) async throws -> URL {
        guard StillRenderer.canWrite(settings.format) else { throw StillExportError.formatNotSupported(settings.format.title) }
        await open()
        await waitForReversedMedia()
        // The open timeline: the playhead's time is on it (a nested sequence's own, when one is open).
        let project = self.project.withoutGradePreviews()
        let rate = project.settings.frameRate
        // On a frame, and inside the timeline (the frame at the very end is the last one).
        let last = max(.zero, project.duration - rate.frame)
        let at = rate.floor(time ?? player.time).clamped(.zero, last)
        try validateExportSources(project, range: TimeRange(start: at, duration: rate.frame), video: true, audio: false)
        guard let built = CompositionBuilder.build(project, library: library, filler: filler) else {
            throw Failure.nothingToExport
        }
        let size = settings.size(for: project.settings)
        let generator = StillRenderer.generator(built, width: size.width, height: size.height, frameRate: rate)
        let image = try await generator.image(at: at.cm).image
        let folder = try EditorModel.freshFolder("Stills")
        let url = folder.appendingPathComponent(EditorModel.fileName(for: project.name) + " " + EditorModel.stamp(at, rate: rate))
            .appendingPathExtension(settings.format.fileExtension)
        try StillRenderer.write(image, format: settings.format, quality: settings.clampedQuality, to: url)
        return url
    }

    /// Pictures every `interval` seconds over the range (thumbnails), and a contact sheet of them last when
    /// `contactSheetColumns` is set. `progress` is called on the main thread with 0…1. Cancel by cancelling the
    /// calling task. The files are in the temporary Frames folder, replaced by the next run.
    @MainActor
    func exportFrames(_ settings: FrameSequenceSettings, progress: ((Double) -> Void)? = nil) async throws -> [URL] {
        let format = settings.still.format
        guard StillRenderer.canWrite(format) else { throw StillExportError.formatNotSupported(format.title) }
        await open()
        await waitForReversedMedia()
        let project = self.project.withoutGradePreviews()
        let times = settings.times(in: project)
        guard !times.isEmpty, let range = settings.range.resolve(in: project) else { throw StillExportError.nothingInRange }
        try validateExportSources(project, range: range, video: true, audio: false)
        guard let built = CompositionBuilder.build(project, library: library, filler: filler) else {
            throw Failure.nothingToExport
        }
        let rate = project.settings.frameRate
        let size = settings.still.size(for: project.settings)
        let generator = StillRenderer.generator(built, width: size.width, height: size.height, frameRate: rate)
        let folder = try EditorModel.freshFolder("Frames")
        let stem = EditorModel.fileName(for: project.name)
        var urls: [URL] = []
        var sheet: [CGImage] = []
        let steps = Double(times.count + (settings.contactSheetColumns == nil ? 0 : 1))
        for (i, time) in times.enumerated() {
            try Task.checkCancellation()
            let image = try await generator.image(at: time.cm).image
            let url = folder.appendingPathComponent(String(format: "%@ %04d", stem, i + 1))
                .appendingPathExtension(format.fileExtension)
            try StillRenderer.write(image, format: format, quality: settings.still.clampedQuality, to: url)
            urls.append(url)
            if settings.contactSheetColumns != nil { sheet.append(image) }
            progress?(Double(i + 1) / steps)
        }
        if let columns = settings.contactSheetColumns, let image = StillRenderer.contactSheet(sheet, columns: columns) {
            let url = folder.appendingPathComponent(stem + " contact sheet").appendingPathExtension(format.fileExtension)
            try StillRenderer.write(image, format: format, quality: settings.still.clampedQuality, to: url)
            urls.append(url)
        }
        progress?(1)
        return urls
    }

    /// Adds pictures (stills, frames or a GIF) to the photo library; asks for add-only access the first time.
    func saveImagesToPhotos(_ urls: [URL]) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw ExportError.photosDenied }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                for url in urls {
                    let options = PHAssetResourceCreationOptions()
                    options.shouldMoveFile = false
                    PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: url, options: options)
                }
            }
        } catch {
            throw ExportError.failed("Saving to Photos failed. \((error as NSError).localizedDescription)")
        }
    }

    // MARK: Animated pictures

    /// The animated formats this device can write: GIF and APNG; WebP only where ImageIO writes it.
    var animatedFormats: [AnimatedImageFormat] { AnimatedImageFormat.allCases.filter(StillRenderer.canWrite) }

    /// About how many bytes the animated picture takes (rough); nil when the range is empty.
    func animatedExportEstimate(_ settings: AnimatedExportSettings) -> Int64? {
        settings.frames(in: rootProject).isEmpty ? nil : settings.estimatedFileSize(project: rootProject)
    }

    /// Starts making a GIF, APNG or WebP of the range (in and out: `.range(markedRange)`, or `.clip(id)`). The
    /// job reports progress and time left and gives the file as a video export does; `saveToPhotos()` adds it as
    /// a picture. Only one export runs at a time.
    @MainActor
    func exportAnimated(settings: AnimatedExportSettings) -> ExportJob {
        let job = ExportJob(kind: .animated)
        guard exporter.begin(job) else {
            job.fail(Failure.alreadyExporting)
            return job
        }
        job.start(work: { [weak self] in
            guard let self else { throw CancellationError() }
            guard StillRenderer.canWrite(settings.format) else {
                throw StillExportError.formatNotSupported(settings.format.title)
            }
            await self.open()
            await self.waitForReversedMedia()
            let project = self.rootProject.withoutGradePreviews()
            guard let range = settings.range.resolve(in: project) else { throw StillExportError.nothingInRange }
            try self.validateExportSources(project, range: range, video: true, audio: false)
            guard let built = CompositionBuilder.build(project, library: self.library, filler: self.filler) else {
                throw Failure.nothingToExport
            }
            self.player.pause()
            let url = try EditorModel.exportFileURL(for: project.name, fileExtension: settings.format.fileExtension)
            return ExportJob.PreparedWork(url: url, estimatedBytes: settings.estimatedFileSize(project: project)) { progress in
                try await AnimatedRenderer.run(built, project: project, settings: settings, to: url, progress: progress)
            }
        })
        return job
    }

    // MARK: Subtitles

    /// Tracks subtitles can be made from (captions tracks and other tracks with titles), top first.
    var subtitleTracks: [Track] { rootProject.subtitleSourceTracks }

    /// Whether a video export of this file type can carry soft subtitles / chapters on this device
    /// (`ExportSettings.embedSubtitles`, `embedChapters`).
    func canEmbedSubtitles(_ fileType: ExportFileType) -> Bool {
        ExportTextTracks.canWrite(.subtitles, fileType: fileType.avFileType)
    }

    func canEmbedChapters(_ fileType: ExportFileType) -> Bool {
        ExportTextTracks.canWrite(.chapters, fileType: fileType.avFileType)
    }

    func hasSubtitleSpeakers(on track: Track, range: ExportRange) -> Bool {
        guard let window = range.resolve(in: rootProject) else { return false }
        return track.clips.contains { clip in
            guard clip.isEnabled, clip.start < window.end, clip.end > window.start, let title = clip.title,
                  !title.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            return title.words.contains { word in
                guard let index = word.speaker else { return false }
                return (0..<64).contains(index)
            }
        }
    }

    private func subtitleSpeakerNames(on track: UUID?, range: ExportRange) -> [Int: String] {
        // A damaged local file may have held a pseudonym. Use numbered
        // labels to keep the original person's name private in that case.
        var names: [Int: String] = [:]
        if let id = track ?? CaptionExport.selection(in: rootProject.captionTracks, explicit: nil)?.id,
           let local = try? DialogueSpeakerNames(folder: store.folder(rootProject.id), sequence: nil, track: id) {
            names = transcripts.exportSpeakerNames(in: rootProject, track: id, range: range).mapValues {
                $0.components(separatedBy: .newlines).joined(separator: " ")
            }
            names.merge(local.values) { _, chosen in chosen }
        }
        for index in 0..<64 where names[index] == nil { names[index] = "Speaker \(index + 1)" }
        return names
    }

    /// Restrict names to the last reviewed values at the point of disclosure.
    /// Removing a pseudonym in another window must not expose the underlying name.
    func subtitlePreview(format: SubtitleFormat, track: UUID?, keepStyling: Bool, range: ExportRange,
                         speakerVoices: Bool, reviewedNames: [Int: String]? = nil)
    -> (text: String, names: [Int: String], hasCues: Bool) {
        var names: [Int: String] = [:]
        if format == .webVTT && speakerVoices {
            names = subtitleSpeakerNames(on: track, range: range)
            if let reviewedNames {
                for index in 0..<64 where names[index] != reviewedNames[index] {
                    names[index] = "Speaker \(index + 1)"
                }
            }
        }
        let options = SubtitleOptions(trackID: track, keepStyling: keepStyling, range: range, speakerNames: names)
        let cues = CaptionExport.cues(in: rootProject, options: options)
        return (SubtitleWriter.text(cues, format: format), names, !cues.isEmpty)
    }

    /// The captions as SRT, WebVTT or a transcript. A nil track selects the top captions track.
    func subtitleText(format: SubtitleFormat, track: UUID? = nil, keepStyling: Bool = false,
                      range: ExportRange = .whole, speakerVoices: Bool = false,
                      reviewedNames: [Int: String]? = nil) -> String {
        subtitlePreview(format: format, track: track, keepStyling: keepStyling, range: range,
                        speakerVoices: speakerVoices, reviewedNames: reviewedNames).text
    }

    /// Write the subtitle text in UTF-8 for sharing. Throws when there are no captions to write.
    func exportSubtitles(format: SubtitleFormat, track: UUID? = nil, keepStyling: Bool = false,
                         range: ExportRange = .whole, speakerVoices: Bool = false,
                         reviewedNames: [Int: String]? = nil) throws -> URL {
        let result = subtitlePreview(format: format, track: track, keepStyling: keepStyling, range: range,
                                     speakerVoices: speakerVoices, reviewedNames: reviewedNames)
        guard result.hasCues else {
            throw ExportError.failed("There are no captions to export. Add captions first, or choose another track.")
        }
        return try CaptionExport.write(result.text, name: EditorModel.fileName(for: rootProject.name), format: format)
    }

    // MARK: Chapters

    /// YouTube chapter lines from the markers ("00:00 Intro"), for the video's description, and what YouTube
    /// would object to (`ChapterWarning.message`).
    func youTubeChapters(range: ExportRange = .whole) -> (text: String, warnings: [ChapterWarning]) {
        rootProject.youTubeChapters(range: range)
    }

    // MARK: Helpers

    /// An emptied folder of the temporary folder.
    static func freshFolder(_ name: String) throws -> URL {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        try? files.removeItem(at: folder)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// A time as "00-01-02-15" (hours, minutes, seconds, frame) for a file name.
    static func stamp(_ time: Time, rate: FrameRate) -> String {
        rate.timecode(time).replacingOccurrences(of: ":", with: "-").replacingOccurrences(of: ";", with: "-")
    }
}
