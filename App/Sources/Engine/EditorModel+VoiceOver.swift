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
        // A first-time permission prompt can outlast the entire clip.
        // Hold the frame the user was looking at before asking.
        speakerAudition.stop()
        player.pause()
        let start = project.settings.frameRate.snap(player.time)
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
        guard project.settings.frameRate.snap(player.time) == start else {
            message = "The playhead moved. Start recording again at the new position."
            return false
        }
        let url = library.folder.appendingPathComponent(UUID().uuidString + ".m4a")
        do {
            try voiceOver.start(to: url, at: start, sequence: sequence)
        } catch VoiceOverRecorder.Failure.microphoneBusy {
            message = "Finish recording in the other window first."
            return false
        } catch {
            message = EditorModel.isOutOfSpace(error) ? "Couldn't record: the storage is full."
                : "Couldn't start recording from the microphone."
            return false
        }
        // At the end there is nothing to play; the voice-over is still recorded from there.
        if start < player.duration { player.play() }
        return true
    }

    /// Stops recording and puts the voice-over on the timeline where it was recorded, as one undo step.
    @MainActor
    func stopVoiceOver() {
        guard voiceOver.isRecording else { return }
        let start = voiceOver.startTime
        let destination = VoiceOverPlacement(start: start, sequence: voiceOver.sequence)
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
            await self.placeVoiceOver(url, at: destination)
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
    func placeVoiceOver(_ url: URL, at destination: VoiceOverPlacement) async {
        guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
              url.deletingLastPathComponent().standardizedFileURL.path == library.folder.standardizedFileURL.path,
              url.pathExtension == "m4a", !rootProject.media.contains(where: { $0.id == id }) else { return }
        // An interruption can race the recorder closing its file. Retry a
        // failed probe once, without treating a read failure as a short take.
        var opened = await MediaLibrary.open(url)
        if opened == nil, !isGone {
            do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
            opened = await MediaLibrary.open(url)
        }
        guard let loaded = opened, loaded.video == nil, loaded.streams.count == 1 else {
            if !isGone { message = "Couldn’t read the microphone recording. No clip was added." }
            return
        }
        guard loaded.length >= EditorModel.shortestVoiceOver else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let streams = await MediaLibrary.audioStreams(of: loaded.streams)
        // Do not fold this edit into a drag or resolve its name before
        // another pending take has had a chance to join the project.
        while isDragging, !isGone {
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
        }
        guard !isGone, !Task.isCancelled, !rootProject.media.contains(where: { $0.id == id }) else { return }
        var item = MediaItem(id: id, name: VoiceOverPlacement.nextName(in: rootProject), kind: .audio,
                             fileName: url.lastPathComponent, duration: loaded.length, hasAudio: true)
        item.audioStreams = streams
        library.install(loaded, for: id)
        var result = VoiceOverPlacement.Result.placed
        let placed = editProject("Record voice-over") { root in
            result = try destination.insert(item, into: &root)
        }
        if placed {
            // A stopped take may already be in the background.
            guard saveNow() else { return }
            waveforms.waveform(for: item) { _ in }
            switch result {
            case .placed: break
            case .binOnly: message = "The sequence was removed. Your voice-over is in the project bin."
            case .silentMix: message = "Voice-over saved. Check Solo and the mixer to hear it."
            }
        } else {
            message = "Couldn't put the voice-over on the timeline."
        }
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
