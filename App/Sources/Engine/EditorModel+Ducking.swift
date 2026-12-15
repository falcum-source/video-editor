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
        guard let track = project.track(dialogueTrack) else { return false }
        var found: [UUID: Waveform] = [:]
        for id in Set(track.clips.map(\.mediaID)) {
            guard let item = project.mediaItem(id) else { continue }
            if let wave = await waveform(of: item) { found[id] = wave }
        }
        var regions: [TimeRange] = []
        let done = proEdit("Auto duck") {
            regions = try $0.autoDuck(dialogueTrack: dialogueTrack, musicTrack: musicTrack, waveforms: found,
                                      settings: settings)
        }
        if done, regions.isEmpty { message = "No speech was found on that track, so the music wasn't lowered." }
        return done && !regions.isEmpty
    }

    /// A media file's waveform, made if needed; nil when it has no sound that can be read.
    @MainActor
    private func waveform(of item: MediaItem) async -> Waveform? {
        await withCheckedContinuation { (done: CheckedContinuation<Waveform?, Never>) in
            // Either returned at once (and the completion is never called) or given to the completion later.
            if let ready = waveforms.waveform(for: item, completion: { done.resume(returning: $0) }) {
                done.resume(returning: ready)
            }
        }
    }
}
