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
        // The streams the dialogue's clips play (a game recording's microphone, not its game sound).
        let found = await streamWaveforms(for: track.clips)
        var regions: [TimeRange] = []
        let done = proEdit("Auto duck") {
            regions = try $0.autoDuck(dialogueTrack: dialogueTrack, musicTrack: musicTrack, waveforms: found,
                                      settings: settings)
        }
        if done, regions.isEmpty { message = "No speech was found on that track, so the music wasn't lowered." }
        return done && !regions.isEmpty
    }
}
