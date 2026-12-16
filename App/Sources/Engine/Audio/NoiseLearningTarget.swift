import EditorCore
import Foundation

/// A background scan learns one recording stream for one particular repair stack.
/// Splits, relinks and Undo can reuse clip IDs while changing what they mean.
struct NoiseLearningTarget {
    private let requestedClip: UUID
    private let sequence: UUID?
    let sound: Clip
    let item: MediaItem

    init?(_ project: Project, clipID: UUID) {
        guard let sound = project.soundClip(for: clipID), !sound.playsAllAudioStreams,
              let item = project.mediaItem(sound.mediaID) else { return nil }
        requestedClip = clipID
        sequence = project.focusedSequence
        self.sound = sound
        self.item = item
    }

    func matches(_ project: Project) -> Bool {
        sequence == project.focusedSequence && sound == project.soundClip(for: requestedClip)
            && item == project.mediaItem(item.id)
    }

    func apply(_ profile: NoiseProfile, to project: inout Project) throws {
        guard matches(project) else { throw EditError.noSound }
        let receiver: UUID
        if let effect = sound.audioEffects.first(where: { $0.kind == .denoise || $0.kind == .enhanceVoice }) {
            receiver = effect.id
        } else {
            receiver = try project.addAudioEffect(.denoise, to: sound.id).id
        }
        try project.setNoiseProfile(profile, of: receiver, in: sound.id)
    }
}
