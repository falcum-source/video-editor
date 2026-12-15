import EditorCore
import Foundation

// Linked clips: a video's picture on a video track and its sound on an audio track, edited together (see
// Core/Sources/EditorCore/Links.swift). Moving, trimming, cutting, deleting, copying and speed changes of one clip
// already act on its whole group; these are the rest.
extension EditorModel {
    /// The clip and every clip linked to it, the clip first (just the clip when it isn't linked). The timeline
    /// shows them all as selected when one of them is.
    func linkedClips(of id: UUID) -> [Clip] { project.linkedClips(of: id) }

    /// Whether the selected clip is linked to others.
    var selectionIsLinked: Bool { selection.map { project.linkedClips(of: $0).count > 1 } ?? false }

    /// The clip whose sound is heard for this one: for a picture with a linked sound clip, that sound clip (its
    /// volume, fades and audio effects are the ones that count); else the clip itself. nil when it has no sound.
    func soundClip(of id: UUID) -> Clip? {
        guard let clip = project.clip(id) else { return nil }
        if let sound = project.linkedSound(of: clip) { return sound }
        return project.hasSound(clip) ? clip : nil
    }

    /// Unlinks the selected clip from the clips linked to it, as one undo step. The picture of a video becomes
    /// silent; its sound clip goes on playing the sound.
    func unlinkSelection() {
        guard let id = selection else { return }
        edit("Unlink") { try $0.unlink(id) }
    }

    /// Links clips so they are edited together, as one undo step. They must start and end at the same times, each
    /// on a track of its own (and a video's picture and sound must play the same part of the file). False, with
    /// `message` saying why, when they can't be linked.
    @discardableResult
    func linkSelection(_ ids: [UUID]) -> Bool {
        let done = edit("Link") { _ = try $0.link(ids) }
        if !done {
            message = "These clips can't be linked: they must start and end at the same time, each on its own track, "
                + "on tracks that aren't locked."
        }
        return done
    }
}
