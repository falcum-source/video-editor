import AVFoundation
import EditorCore
import Foundation
import UIKit

// Voice-over: record the microphone while the timeline plays, and put the recording where it was recorded.
extension EditorModel {
    /// Shorter recordings are taken for a slip of the finger and thrown away.
    static let shortestVoiceOver = Time(seconds: 0.3)

    /// How long the voice-over being recorded is so far. `voiceOverLevel` is published on every meter reading
    /// while recording, so a screen that watches the model sees this move too.
    var voiceOverElapsed: Time { voiceOver.isRecording ? Time(seconds: voiceOver.elapsed) : .zero }

    /// Starts recording a voice-over at the playhead and plays the timeline from there, so the speaker hears what
    /// they talk over. False, with `message` saying why, if it can't start.
    @MainActor
    func startVoiceOver() async -> Bool {
        guard !voiceOver.isRecording, voiceOverRequest == nil, !isGone, !Task.isCancelled else { return false }
        let sequence = project.focusedSequence
        let request = UUID()
        voiceOverRequest = request
        defer { if voiceOverRequest == request { voiceOverRequest = nil } }
        let allowed = await VoiceOverRecorder.requestPermission()
        guard voiceOverRequest == request, !isGone, !Task.isCancelled,
              sequence == project.focusedSequence, !voiceOver.isRecording else { return false }
        guard allowed else {
            message = "Destinova Studio can't use the microphone. Turn it on in Settings, Privacy & Security, Microphone."
            return false
        }
        speakerAudition.stop()
        player.pause()
        let start = project.settings.frameRate.snap(player.time)
        let url = library.folder.appendingPathComponent(UUID().uuidString + ".m4a")
        do {
            try voiceOver.start(to: url, at: start)
        } catch {
            message = EditorModel.isOutOfSpace(error) ? "Couldn't record: the storage is full."
                : "Couldn't start recording from the microphone."
            return false
        }
        // At the end there is nothing to play; the voice-over is still recorded from there.
        if player.time < player.duration { player.play() }
        return true
    }

    /// Stops recording and puts the voice-over on the timeline where it was recorded, as one undo step.
    @MainActor
    func stopVoiceOver() {
        guard voiceOver.isRecording else { return }
        let start = voiceOver.startTime
        player.pause()
        guard let url = voiceOver.stop() else { return }
        player.seek(to: start)
        pendingVoiceOvers += 1
        let time = VoiceOverSaveTime()
        Task { @MainActor in
            defer {
                self.pendingVoiceOvers -= 1
                time.finish()
            }
            await self.placeVoiceOver(url, at: start)
        }
    }

    /// Stops recording and throws the recording away.
    @MainActor
    func cancelVoiceOver() {
        voiceOverRequest = nil
        guard voiceOver.isRecording else { return }
        let start = voiceOver.startTime
        player.pause()
        voiceOver.cancel()
        player.seek(to: start)
    }

    // MARK: Placing the recording

    @MainActor
    private func placeVoiceOver(_ url: URL, at start: Time) async {
        let files = FileManager.default
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let length = try? await asset.load(.duration), length.isNumeric,
              Time(length) >= EditorModel.shortestVoiceOver else {
            try? files.removeItem(at: url)
            return
        }
        guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { return }
        let item = MediaItem(id: id, name: nextVoiceOverName(), kind: .audio, fileName: url.lastPathComponent,
                             duration: Time(length), hasAudio: true)
        await library.open([item])
        // A drag takes every change into its own undo step: this waits for its end.
        while isDragging { try? await Task.sleep(nanoseconds: 100_000_000) }
        guard !isGone else {
            try? files.removeItem(at: url)
            return
        }
        let placed = edit("Record voice-over") { project in
            project.media.append(item)
            let rate = project.settings.frameRate
            let length = max(rate.frame, rate.floor(item.duration))
            let range = TimeRange(start: start, duration: length)
            var track = project.audioTracks.first { track in
                !track.locked && !track.clips.contains { $0.range.overlaps(range) }
            }?.id
            if track == nil { track = project.addTrack(.audio) }
            guard let track else { throw EditError.trackLocked }
            // The track is free there, so nothing is cut: it lands exactly where it was recorded.
            _ = try project.insert(media: item.id, inTrack: track, at: start, mode: .overwrite)
        }
        if placed {
            // The scene may already be in the background. Do not wait for
            // another edit or the debounce timer to persist a finished take.
            saveNow()
            // Made now, so the timeline can draw it straight away.
            waveforms.waveform(for: item) { _ in }
        } else {
            message = "Couldn't put the voice-over on the timeline."
            try? files.removeItem(at: url)
        }
    }

    /// "Voice-over 1", "Voice-over 2"…: one more than the highest so far.
    private func nextVoiceOverName() -> String {
        let prefix = "Voice-over "
        let highest = project.media.compactMap { item -> Int? in
            guard item.name.hasPrefix(prefix) else { return nil }
            return Int(item.name.dropFirst(prefix.count))
        }.max() ?? 0
        return prefix + String(highest + 1)
    }
}

/// Keep the short file probe and project save together when the app goes
/// into the background. Each pending take owns its own expiration handler.
@MainActor
private final class VoiceOverSaveTime {
    private var task = UIBackgroundTaskIdentifier.invalid

    init() {
        task = UIApplication.shared.beginBackgroundTask(withName: "Save voice-over") { [weak self] in
            MainActor.assumeIsolated { self?.finish() }
        }
    }

    func finish() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}
