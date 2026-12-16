import EditorCore
import Foundation

/// Opening older projects fills bin metadata in the background. That work can finish
/// while recognition is running. Check the edit and audio sources without depending
/// on picture dimensions, bin details or unused recordings' newly discovered tracks.
enum CaptionInputs {
    /// Resolve linked sound before filtering. Removing a disabled sound clip first
    /// would make its picture look like a second selectable recording.
    static func audioSources(in project: Project) -> [CaptionAudioSource] {
        guard project.tracks.contains(where: { $0.clips.contains { !$0.isEnabled || $0.muted } }) else {
            return project.captionAudioSources()
        }
        let eligible = Set(project.transcribedClips().map { $0.clip.id })
        var picker = project
        for i in picker.tracks.indices {
            picker.tracks[i].clips.removeAll { !eligible.contains($0.id) }
        }
        return picker.captionAudioSources()
    }

    /// Picking a track overrides its fader and mute switch, never an individual clip's mute or Enable state.
    static func canListen(_ choice: CaptionAudioChoice, in project: Project) -> Bool {
        let clips = project.transcribedClips()
        guard case .tracks(let ids) = choice else { return !clips.isEmpty }
        let available = Set(clips.map { $0.trackID })
        return !ids.isEmpty && ids.allSatisfy(available.contains)
    }

    /// The picker chooses timeline strips. The mix then reads streams by
    /// index, so a replacement file with reordered tracks could send a
    /// different microphone to recognition. Check only the routed recordings.
    static func unverifiedRecording(in listening: Project, matches: (MediaItem) -> Bool) -> MediaItem? {
        let flat = listening.flattenedForPlayback()
        let routed = Set(flat.tracks.filter { !flat.mixPaths(for: $0).isEmpty }.map(\.id))
        var checked = Set<UUID>()
        for (clip, track) in flat.transcribedClips() where routed.contains(track) {
            guard clip.volume > 0 || clip.keyframes.volume.contains(where: { $0.value > 0 }),
                  checked.insert(clip.mediaID).inserted, let item = flat.mediaItem(clip.mediaID),
                  item.kind == .audio || item.kind == .video else { continue }
            if !matches(item) { return item }
        }
        return nil
    }

    /// Only wait for reverse copies that this mix can actually play.
    /// A linked picture's copy or a muted lane cannot block another mic.
    static func reverseAudio(in listening: Project) -> [UUID: Set<Int>] {
        let flat = listening.flattenedForPlayback()
        guard flat.tracks.contains(where: { $0.clips.contains { $0.reversed && !$0.freeze } }) else { return [:] }
        let routed = Set(flat.tracks.filter { !flat.mixPaths(for: $0).isEmpty }.map(\.id))
        var result: [UUID: Set<Int>] = [:]
        for (clip, track) in flat.transcribedClips() where clip.reversed && !clip.freeze && routed.contains(track) {
            guard clip.volume > 0 || clip.keyframes.volume.contains(where: { $0.value > 0 }),
                  let item = flat.mediaItem(clip.mediaID), item.kind == .video || item.kind == .audio else { continue }
            let streams = clip.audioStreams(of: item.audioStreamCount)
            if !streams.isEmpty { result[item.id, default: []].formUnion(streams) }
        }
        return result
    }

    static func match(_ current: Project, _ snapshot: Project, allowingDiscovery: Bool = false) -> Bool {
        guard current.id == snapshot.id, current.focusedSequence == snapshot.focusedSequence,
              current.settings == snapshot.settings, current.tracks == snapshot.tracks,
              current.nested == snapshot.nested, current.masterVolume == snapshot.masterVolume,
              current.mix == snapshot.mix, current.media.count == snapshot.media.count else { return false }
        let tracks = snapshot.tracks + snapshot.nested.flatMap(\.tracks)
        let used = Set(tracks.flatMap { $0.clips.filter(\.isEnabled).map(\.mediaID) })
        for (now, before) in zip(current.media, snapshot.media) {
            guard now.id == before.id, now.fileName == before.fileName, now.kind == before.kind,
                  now.duration == before.duration, now.hasAudio == before.hasAudio else { return false }
            if used.contains(now.id), now.audioStreams != before.audioStreams,
               !(allowingDiscovery && before.audioStreams == nil) { return false }
        }
        return true
    }
}
