import EditorCore
import Foundation

// Auto ducking: the music goes down under speech (Core: Ducking.swift; docs/effects-and-keyframes.md, "Trim tools,
// marks and shuttle").
extension EditorModel {
    /// Lowers the music track under the speech on the dialogue track by writing volume keyframes on its clips, as
    /// one undo step ("Auto duck"). Waits for the dialogue's waveforms (made in the background the first time).
    /// False, with `message` saying why, when nothing was ducked.
    @MainActor
    @discardableResult
    func autoDuck(dialogueTrack: UUID, musicTrack: UUID, settings: DuckingSettings = DuckingSettings()) async -> Bool {
        let snapshot = project, path = timelinePath
        do {
            let input = try await Task.detached(priority: .userInitiated) {
                try DuckingInput(snapshot, dialogue: dialogueTrack, music: musicTrack)
            }.value
            var waves: [UUID: Waveform] = [:]
            for (route, key) in input.routes {
                guard !Task.isCancelled, !isGone else { return false }
                guard let item = snapshot.mediaItem(route.mediaID) else { throw EditError.noSound }
                let wave: Waveform? = await withCheckedContinuation { done in
                    if let ready = waveforms.waveform(for: item, streams: route.streams, completion: {
                        done.resume(returning: $0)
                    }) { done.resume(returning: ready) }
                }
                guard let wave, !wave.isEmpty else { throw EditError.noSound }
                waves[key] = wave
            }
            guard !Task.isCancelled, !isGone else { return false }
            let result = try await Task.detached(priority: .userInitiated) { [waves] in
                try input.duck(waves, settings: settings)
            }.value
            guard !Task.isCancelled, !isGone else { return false }
            guard !isDragging, timelinePath == path, project == snapshot else {
                message = "The timeline changed. Run Auto duck again."
                return false
            }
            guard let result else {
                message = "No speech was found on that track, so the music wasn't lowered."
                return false
            }
            return proEdit("Auto duck") { p in
                guard let index = p.tracks.firstIndex(where: { $0.id == musicTrack }) else {
                    throw EditError.noSuchTrack
                }
                p.tracks[index] = result
            }
        } catch {
            guard !Task.isCancelled, !isGone else { return false }
            message = (error as? EditError) == .noSound
                ? "Couldn’t read all dialogue tracks. Check for offline files and try again."
                : EditorModel.describe(error)
            return false
        }
    }
}
