import EditorCore
import Foundation

// Sound moods for the screens and the `audio.mood.<id>` actions: `SoundMood.allCases` in groups (`group.title`),
// each with `title`, `summary` and `symbol`. On a clip a mood is an audio effect of kind `.mood` (`effect.mood`,
// `effect.title`); its settings are amount (keyframe it to fade the mood in and out), tone, space and character.
// docs/effects-and-keyframes.md, "Sound moods".
extension EditorModel {
    /// Adds a sound mood to the sound of a clip (the selected one when nil; a picture's linked sound clip), after
    /// its other audio effects. "Ears ringing" fades back by itself from the playhead. One undo step named after the
    /// mood; false, with `message`, when the clip has no sound of its own or its track is locked.
    @discardableResult
    func addSoundMood(_ mood: SoundMood, to clipID: UUID? = nil) -> Bool {
        guard let id = clipID ?? selection, let sound = soundClip(of: id) else {
            message = "Pick a clip with sound for \(mood.title)."
            return false
        }
        let time = player.time
        let done = edit(mood.title) { _ = try $0.addSoundMood(mood, to: sound.id, at: time) }
        if !done { message = "Couldn't add \(mood.title) here." }
        return done
    }

    /// Changes which mood a sound mood effect is, keeping its settings and keyframes. One undo step.
    @discardableResult
    func setSoundMood(_ mood: SoundMood, of effectID: UUID, in clipID: UUID) -> Bool {
        edit("Sound mood") { try $0.setSoundMood(mood, of: effectID, in: clipID) }
    }
}
