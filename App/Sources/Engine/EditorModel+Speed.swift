import AVFoundation
import EditorCore
import Foundation
import os

// Speed ramps, reverse, freeze frames and smooth slow motion (Core: TimeRemap.swift; engine:
// TimeRemapRenderer.swift, ReverseProxy.swift). Each edit acts on the selected clip and its linked clips, as one
// undo step. Screens observe `model.reverseProgress` (`fraction` 0…1, `isRunning`, `mediaIDs`) while reversed
// copies of files are made.
extension EditorModel {
    /// The selected clip's speed ramp (keys at clip times, read on the clip as it plays now; each key stays on its
    /// picture). No keys clears it. False when it can't be set.
    @discardableResult
    func setSpeedRamp(_ keys: [SpeedKey]) -> Bool {
        guard let id = selection else { return false }
        return edit("Speed ramp") { _ = try $0.setSpeedRamp(id, keys) }
    }

    /// A ready-made ramp on the selected clip; the slow-mo hit slows down for the moment under the playhead.
    @discardableResult
    func applySpeedRampPreset(_ preset: SpeedRampPreset) -> Bool {
        guard let id = selection else { return false }
        let time = player.time
        return edit(preset.title) { _ = try $0.applySpeedRampPreset(preset, to: id, at: time) }
    }

    /// Back to one steady speed on the selected clip.
    @discardableResult
    func clearSpeedRamp() -> Bool {
        guard let id = selection else { return false }
        return edit("Remove speed ramp") { _ = try $0.clearSpeedRamp(id) }
    }

    /// Plays the selected clip (and its sound) backwards, or forwards again. The reversed copy of its file is made in
    /// the background (`reverseProgress`); until then the preview steps backwards and is silent.
    @discardableResult
    func setReversed(_ on: Bool) -> Bool {
        guard let id = selection else { return false }
        let changed = project.clip(id)?.reversed != on
        let done = edit(on ? "Reverse" : "Play forwards") { p in
            let previous = p.linkedClips(of: id).filter { !$0.masks.isEmpty && $0.reversed != on }
            _ = try p.setReversed(id, on)
            for clip in previous { alignMouthMasks(from: clip, to: clip.id, in: &p) }
        }
        if done, changed, let warning = MouthBlur.reversalWarning(in: project, clipID: id) {
            message = warning
        }
        return done
    }

    /// Holds the frame under the playhead for `duration` (the selected clip's, else the top video clip there), and
    /// selects the still.
    @discardableResult
    func freezeFrame(duration: Time = Time(seconds: 2)) -> Bool {
        let time = player.time
        let target = selectedClip.flatMap { clip in
            clip.range.contains(project.settings.frameRate.snap(time)) ? clip.id : nil
        }
        var still: UUID?
        var checkStill = false
        let done = edit("Freeze frame") { p in
            let before = p
            let frame = try p.freezeFrame(at: time, duration: duration, in: target)
            still = frame.id
            // Look up the actual source on the chosen track before the split.
            if let at = p.locate(frame.id),
               let source = before.track(p.tracks[at.track].id)?.clip(at: frame.start),
               source.reversed, !source.masks.isEmpty {
                let aligned = alignMouthMasks(from: source, to: frame.id, in: &p)
                checkStill = source.masks.filter { $0.hasTrackedRedaction }.count > aligned
            }
        }
        if done, let still {
            selection = still
            if checkStill { message = "Check the blur on the frozen frame. A reversed clip can hold a different picture." }
        }
        return done
    }

    @discardableResult
    private func alignMouthMasks(from clip: Clip, to id: UUID, in p: inout Project) -> Int {
        guard let item = p.mediaItem(clip.mediaID), let entry = library.entry(item.id),
              let revision = entry.fileIdentity,
              entry.asset.url.standardizedFileURL == library.url(item).standardizedFileURL else { return 0 }
        return mouthMasks.align(from: clip, to: id, in: &p, url: entry.asset.url, revision: revision)
    }

    /// How the selected clip is drawn where it plays slower than its media's frames.
    @discardableResult
    func setSlowMotionQuality(_ quality: SlowMotionQuality) -> Bool {
        guard let id = selection else { return false }
        return edit("Slow motion") { try $0.setSlowMotionQuality(id, quality) }
    }

    // MARK: Reversed copies

    /// Starts making the reversed copies the project's reversed clips need and opens those already made. Cheap when
    /// there is nothing to do; called after every change and when the project opens. From the main thread.
    func prepareReversedMedia(retryMissingAudio: Bool = false) {
        // The open sequence may hide other timelines from the inspector. Exports always
        // include their content. Scan once without building a flattened playback plan on every edit.
        guard !retired else { return }
        let root = rootProject
        var needed = Set<UUID>()
        func collect(_ tracks: [Track]) {
            for track in tracks {
                for clip in track.clips where clip.isEnabled && clip.reversed && !clip.freeze { needed.insert(clip.mediaID) }
            }
        }
        collect(root.tracks)
        for sequence in root.nested { collect(sequence.tracks) }
        for id in needed where reverseProgress.jobs[id] == nil {
            guard let item = root.mediaItem(id), !item.fileName.isEmpty, item.kind == .video || item.kind == .audio else { continue }
            if let copy = library.reversed.entry(id) {
                let missing = copy.hasMissingAudio || (item.kind == .video && copy.video == nil)
                if !retryMissingAudio || !missing { continue }
            }
            let source = library.url(item)
            guard let entry = library.entry(id), let revision = entry.fileIdentity,
                  entry.length == item.duration, entry.asset.url.standardizedFileURL == source.standardizedFileURL else { continue }
            let urls = MediaDerivativeKey.reversed(item, revision: revision, mediaFolder: library.folder)
            let progress = reverseProgress
            progress.begin(id)
            progress.jobs[id] = Task { @MainActor [weak self] in
                defer {
                    progress.end(id)
                    // Relinking or Undo can replace the source while its copy is being written.
                    if let self, self.rootProject.mediaItem(id)?.fileName != item.fileName ||
                        self.rootProject.mediaItem(id)?.duration != item.duration ||
                        self.library.entry(id)?.fileIdentity != revision {
                        self.prepareReversedMedia()
                    }
                }
                do {
                    try Task.checkCancellation()
                    let worker = Task.detached(priority: .utility) {
                        try await EditorModel.makeReversedCopy(of: item, source: source, revision: revision, urls: urls) { value in
                            Task { @MainActor in progress.report(id, value) }
                        }
                    }
                    let copy = try await withTaskCancellationHandler {
                        try await worker.value
                    } onCancel: {
                        worker.cancel()
                    }
                    try Task.checkCancellation()
                    guard let self, !self.retired, let current = self.rootProject.mediaItem(id), current.fileName == item.fileName else { return }
                    if !current.matchesAudioTrackIDs(copy.sourceTrackIDs), self.message == nil {
                        self.message = "Reversed audio is muted for “\(item.name)” because its tracks changed. Restore the original recording."
                    } else if copy.hasMissingAudio, self.message == nil {
                        self.message = "Some audio tracks in “\(item.name)” couldn’t be reversed. Check the original recording and available storage."
                    }
                    if current.kind == .video, copy.video == nil, self.message == nil {
                        self.message = "Couldn’t prepare the reversed picture for “\(item.name)”. Playback is approximate. Check storage or play forwards before exporting."
                    }
                    if self.library.installReversed(copy, for: current) { self.rebuildPlayer() }
                } catch is CancellationError {
                } catch {
                    guard !Task.isCancelled, self?.retired == false, self?.rootProject.mediaItem(id)?.fileName == item.fileName else { return }
                    importLog.error("A reversed copy of \(item.name, privacy: .private) couldn't be made: \(error.localizedDescription, privacy: .public)")
                    self?.message = "The reversed clip couldn't be prepared, so it plays as a rough preview."
                }
            }
        }
    }

    /// Waits until the reversed copies being made are done (an export waits, so it never has the rough preview).
    @MainActor
    func waitForReversedMedia() async {
        prepareReversedMedia(retryMissingAudio: true)
        while let job = reverseProgress.jobs.values.first { await job.value }
    }

    /// Opens a file's reversed copies, making them first if they aren't in the project's folder yet.
    private static func makeReversedCopy(of item: MediaItem, source: URL, revision: MediaFileIdentity,
                                         urls: (video: URL, audio: URL),
                                         progress: @escaping (Double) -> Void) async throws -> ReversedMedia.Copy {
        guard MediaFileIdentity.readOnWorker(source) == revision else { throw CocoaError(.fileReadUnknown) }
        let files = FileManager.default
        try files.createDirectory(at: urls.video.deletingLastPathComponent(), withIntermediateDirectories: true)
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        var video: AVAssetTrack?, audio: AVAssetTrack?
        if item.kind == .video { video = try await asset.loadTracks(withMediaType: .video).first }
        // Every sound track of a file with several (a game's and a microphone's), each reversed on its own.
        var streams: [AVAssetTrack] = []
        if item.hasAudio || item.kind == .audio { streams = try await asset.loadTracks(withMediaType: .audio) }
        // Legacy projects discover stream metadata after playback opens. Reverse the
        // actual tracks now so choosing a second microphone later has a ready copy.
        let ids = streams.map { Int($0.trackID) }
        // A changed microphone order invalidates audio only. A picture-only
        // export must still have its reversed frames.
        if !item.matchesAudioTrackIDs(ids) { streams.removeAll() }
        let audioURLs = ids.enumerated().map { index, id in
            ReversedMedia.audioURL(urls.audio, stream: index, sourceTrackID: id)
        }
        audio = streams.first
        let share = video != nil && audio != nil ? 0.8 : 1.0   // the picture takes most of the time
        let options = [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        var reversedVideo: AVAssetTrack?, reversedAudio: AVAssetTrack?
        var assets: [AVURLAsset] = []
        if let video, let color = await MediaLibrary.colorInfo(of: video),
           !item.isHDR || item.color?.transfer == color.transfer {
            let format = ReverseVideoFormat(color: color)
            do {
                try await ReverseCacheWriter.shared.prepare(urls.video, valid: { await format.valid($0) }) { url in
                    try await ReverseProxyMaker.reverseVideo(asset, track: video, length: item.duration,
                                                             format: format, to: url) { done in
                        progress(done * share)
                    }
                }
                let copy = AVURLAsset(url: urls.video, options: options)
                reversedVideo = try await copy.loadTracks(withMediaType: .video).first
                assets.append(copy)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A device without an HDR encoder can still reverse the
                // microphones. Export checks picture and sound separately.
                importLog.error("Reverse picture failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        try Task.checkCancellation()
        // Keep the stream index even when only one mic fails. The other
        // tracks and picture remain usable. Exports check the selected ones.
        let before = video == nil ? 0 : share
        var reversedStreams = [AVAssetTrack?](repeating: nil, count: streams.count)
        var audioFiles: [Int: (url: URL, revision: MediaFileIdentity)] = [:]
        for (n, track) in streams.enumerated() {
            try Task.checkCancellation()
            let url = audioURLs[n]
            let from = before + (1 - before) * Double(n) / Double(streams.count)
            let part = (1 - before) / Double(streams.count)
            do {
                try await ReverseCacheWriter.shared.prepare(url, valid: {
                    ReverseProxyMaker.completeAudio($0, length: item.duration)
                }) { draft in
                    try await ReverseProxyMaker.reverseAudio(asset, track: track, length: item.duration, to: draft) { done in
                        progress(from + part * done)
                    }
                }
                guard let revision = MediaFileIdentity.readOnWorker(url) else { continue }
                let copy = AVURLAsset(url: url, options: options)
                guard let sound = try await copy.loadTracks(withMediaType: .audio).first,
                      MediaFileIdentity.readOnWorker(url) == revision else { continue }
                if n == 0 { reversedAudio = sound }
                reversedStreams[n] = sound
                audioFiles[n] = (url, revision)
                assets.append(copy)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Retry a failed stream on export, not on every timeline edit.
                continue
            }
        }
        var made = ReversedMedia.Copy(video: reversedVideo, audio: reversedAudio, assets: assets)
        made.audioStreams = reversedStreams
        made.audioFiles = audioFiles
        made.sourceTrackIDs = ids
        made.hold = await PictureHold.load(reversedVideo)
        guard MediaFileIdentity.readOnWorker(source) == revision else { throw CocoaError(.fileReadUnknown) }
        made.sourceRevision = revision
        made.sourceLength = item.duration
        return made
    }
}
