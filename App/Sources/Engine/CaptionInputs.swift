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

    /// Build the temporary speech mix from sound owners only. Legacy
    /// compound expansion splits pictures and audio into separate copies,
    /// so a picture can lose its linked sound partner and start playing
    /// another microphone even when its host was excluded. Resolve links
    /// before trimming, dropping muted strips or selecting camera angles.
    /// Keep the original IDs so selection, capture and rendering agree.
    static func speechMix(_ routed: Project) -> Project {
        guard !routed.nested.isEmpty else { return routed }
        var mix = routed
        let media = Dictionary(routed.media.indices.lazy.map { (routed.media[$0].id, $0) },
                               uniquingKeysWith: { first, _ in first })
        for i in routed.nested.indices {
            let sequence = routed.nested[i]
            let owners = ClipSoundIndex(sequence.tracks)
            let cameras = Set(sequence.multicam?.angles.compactMap(\.videoTrackID) ?? [])
            var tracks = sequence.tracks
            // Expansion inherits the host's Solo switch. Resolve the
            // inner selection first, including sends to a soloed submix.
            if tracks.contains(where: \.solo) {
                var inner = routed
                inner.tracks = tracks
                for j in tracks.indices where !tracks[j].solo && inner.mixPaths(for: tracks[j]).isEmpty {
                    tracks[j].muted = true
                }
            }
            for j in tracks.indices where tracks[j].kind == .video {
                // Only the angle's dedicated sound strip may contribute
                // audio. The chosen camera can be a different recording.
                if cameras.contains(tracks[j].id) {
                    tracks[j].clips = []
                    continue
                }
                // Carry unpaired microphones through the compound sound
                // host. Never revive a disabled or muted partner's picture.
                tracks[j].kind = .audio
                for k in tracks[j].clips.indices {
                    let clip = tracks[j].clips[k]
                    let item = media[clip.mediaID].map { routed.media[$0] }
                    if !owners.playsOwnSound(clip, on: .video, item: item) {
                        tracks[j].clips[k].isEnabled = false
                    }
                }
            }
            mix.nested[i].tracks = tracks
        }
        return mix
    }

    /// The picker chooses timeline strips. The mix then reads streams by
    /// index, so a replacement file with reordered tracks could send a
    /// different microphone to recognition. Check only the routed recordings.
    static func unverifiedRecording(in listening: Project, include: (MediaItem, Clip) -> Bool = { _, _ in true },
                                    matches: (MediaItem) -> Bool) -> MediaItem? {
        var changed: MediaItem?
        var checked = Set<UUID>()
        let range = TimeRange(start: .zero, duration: listening.duration)
        ExportSources.visit(listening, range: range, video: false, audio: true) { item, clip, _, _ in
            guard changed == nil else { return }
            if checked.insert(item.id).inserted, !matches(item) {
                changed = item
            } else if !include(item, clip) {
                changed = item
            }
        }
        return changed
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
