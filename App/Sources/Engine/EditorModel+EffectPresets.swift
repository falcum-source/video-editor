import EditorCore
import Foundation

// Effect presets and transition curves for the screens. Presets: `EffectPreset.builtIn` (name to show: `name`);
// the gaming effects and transitions are in docs/effects-and-keyframes.md.
extension EditorModel {
    /// Adds a preset's effects to a clip (the selected one when nil), after its own. Animated presets ("Hit shake",
    /// "Velocity punch"…) start at the playhead. One undo step named after the preset. False if it can't be done
    /// (no clip, a sound clip, a locked track).
    @discardableResult
    func applyEffectPreset(_ preset: EffectPreset, to clipID: UUID? = nil) -> Bool {
        guard let id = clipID ?? selection else { return false }
        let time = player.time
        let done = edit(preset.name) { _ = try $0.applyEffectPreset(preset, to: id, at: time) }
        if !done { message = "Couldn't add \(preset.name) here." }
        return done
    }

    /// Changes how a clip's transition (from the clip before it) speeds up and slows down, keeping its kind and
    /// length. One undo step "Transition"; false when the clip has no transition or can't be changed.
    @discardableResult
    func setTransitionEasing(_ easing: Easing, for clipID: UUID) -> Bool {
        guard var transition = project.clip(clipID)?.transitionIn else { return false }
        transition.easing = easing.normalized
        return edit("Transition") { try $0.setTransition(clipID, transition) }
    }
}
