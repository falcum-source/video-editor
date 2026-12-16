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
        let id = UUID()
        let url = voiceOverRecovery.recording(id)
        do {
            try voiceOver.start(to: url, at: start, sequence: sequence)
            voiceOverRecovery.began(id)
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
        if let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) {
            voiceOverRecovery.stopped(id)
        }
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
        if let file = voiceOver.stop(), let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) {
            voiceOverRecovery.stopped(id)
            discardCapturedVoiceOver(id)
        }
        player.seek(to: start)
    }

    @MainActor
    private func discardCapturedVoiceOver(_ id: UUID) {
        do { try voiceOverRecovery.discardCapture(id, in: rootProject) }
        catch { message = "Couldn’t safely delete this recording. Check the file in the project’s Media folder." }
    }

    // MARK: Placing the recording

    @MainActor
    func placeVoiceOver(_ url: URL, at destination: VoiceOverPlacement) async {
        guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
              url.deletingLastPathComponent().standardizedFileURL.path == library.folder.standardizedFileURL.path,
              url.pathExtension == "m4a", !rootProject.media.contains(where: { $0.id == id }) else { return }
        defer {
            // An unreadable take becomes available for another attempt.
            // An unsaved edit remains reserved until its snapshot is on disk.
            if rootProject.mediaItem(id) == nil, !voiceOverRecovery.release(id), !isGone {
                message = "Couldn’t save a recovery entry. Check the recording in the project’s Media folder."
            }
        }
        guard let identity = voiceOverRecovery.sealedCapture(id, in: rootProject) else {
            if !isGone { message = "The recording changed. Check the file in the project’s Media folder." }
            return
        }
        // An interruption can race the recorder closing its file. Retry a
        // failed probe once, without treating a read failure as a short take.
        var opened = await MediaLibrary.open(url)
        if opened == nil, !isGone {
            do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
            opened = await MediaLibrary.open(url)
        }
        guard let loaded = opened, loaded.fileIdentity == identity, loaded.video == nil, loaded.streams.count == 1 else {
            if !isGone { message = "Couldn’t read this take. Open Voice-over to check for an unfinished recording." }
            return
        }
        guard loaded.length >= EditorModel.shortestVoiceOver else {
            discardCapturedVoiceOver(id)
            return
        }
        let streams = await MediaLibrary.audioStreams(of: loaded.streams)
        // Do not fold this edit into a drag or resolve its name before
        // another pending take has had a chance to join the project.
        while isDragging, !isGone {
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
        }
        guard !isGone, !Task.isCancelled else { return }
        guard streams.first?.channels == 1, voiceOverRecovery.sealedCapture(id, in: rootProject) == identity else {
            message = "The recording changed. Check the file in the project’s Media folder."
            return
        }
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

    @MainActor
    func unfinishedVoiceOvers() async -> [PendingVoiceOver] {
        guard !isGone, ownsSavedSource(), let saved = store.savedProject(rootProject.id) else { return [] }
        let recovery = voiceOverRecovery, snapshot = rootProject
        return await Task.detached(priority: .utility) {
            recovery.pending(in: snapshot, saved: saved)
        }.value
    }

    /// Explicit recovery never changes the current cut or plays private audio.
    @MainActor
    func recoverVoiceOver(_ take: PendingVoiceOver) async -> Bool {
        let recovery = voiceOverRecovery
        guard readyToLeave, ownsSavedSource(), let saved = store.savedProject(rootProject.id),
              !take.receipt.referenced(in: saved), recovery.reserve(take, in: rootProject) else { return false }
        pendingVoiceOvers += 1
        defer {
            pendingVoiceOvers -= 1
            if rootProject.mediaItem(take.id) == nil { recovery.release(take.id) }
        }
        let file = recovery.recording(take.id)
        guard let loaded = await MediaLibrary.open(file), loaded.fileIdentity == take.identity,
              loaded.video == nil, loaded.streams.count == 1, loaded.length >= Self.shortestVoiceOver else { return false }
        let streams = await MediaLibrary.audioStreams(of: loaded.streams)
        guard streams.first?.channels == 1, !isGone, !Task.isCancelled, !isDragging, ownsSavedSource(),
              recovery.matches(take, in: rootProject) else { return false }
        var item = MediaItem(id: take.id, name: VoiceOverPlacement.nextName(in: rootProject), kind: .audio,
                             fileName: take.receipt.name, duration: loaded.length, hasAudio: true)
        item.audioStreams = streams
        library.install(loaded, for: item.id)
        guard editProject("Recover voice-over", { $0.media.append(item) }) else { return false }
        return saveNow()
    }

    @MainActor
    func voiceOverInExport(_ take: PendingVoiceOver) -> Bool {
        store.exportSources.protectsRecording(project: rootProject.id, name: take.receipt.name)
    }

    @MainActor
    func discardVoiceOver(_ take: PendingVoiceOver) -> Bool {
        guard readyToLeave, ownsSavedSource(), !store.conflicts.protects(rootProject.id),
              let saved = store.savedProject(rootProject.id),
              !take.receipt.referenced(in: saved) else { return false }
        do {
            versionKeeper.flush()
            try voiceOverRecovery.discard(take, in: rootProject, exports: store.exportSources)
            return true
        } catch { return false }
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
