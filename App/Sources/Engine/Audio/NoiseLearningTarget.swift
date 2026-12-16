import EditorCore
import Foundation

extension Project {
    /// Opening a project reads codecs and dates in the background. The panel and
    /// missing picture metadata can fill in while a long loudness scan is running.
    /// Keep the full edit, including nested tracks, focus, routing and stream layouts.
    func matchesLoudnessScan(_ original: Project) -> Bool {
        var current = self, baseline = original
        current.panel = ProjectPanel()
        baseline.panel = ProjectPanel()
        if media != original.media {
            guard media.elementsEqual(original.media, by: { $0.matchesAudioScan($1) }) else { return false }
            current.media = original.media
        }
        return current == baseline
    }
}

private extension MediaItem {
    func matchesAudioScan(_ original: MediaItem) -> Bool {
        var current = self
        if original.width == 0 || original.height == 0 {
            current.width = original.width
            current.height = original.height
        }
        if original.frameRate == nil { current.frameRate = nil }
        if original.color == nil { current.color = nil }
        return current == original
    }
}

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
            && project.mediaItem(item.id)?.matchesAudioScan(item) == true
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
