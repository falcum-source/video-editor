import EditorCore

/// Opening older projects fills bin metadata in the background. That work can finish
/// while recognition is running. Check the edit and audio sources without depending
/// on picture dimensions, bin details or unused recordings' newly discovered tracks.
enum CaptionInputs {
    static func match(_ current: Project, _ snapshot: Project) -> Bool {
        guard current.id == snapshot.id, current.focusedSequence == snapshot.focusedSequence,
              current.settings == snapshot.settings, current.tracks == snapshot.tracks,
              current.nested == snapshot.nested, current.masterVolume == snapshot.masterVolume,
              current.mix == snapshot.mix, current.media.count == snapshot.media.count else { return false }
        let tracks = snapshot.tracks + snapshot.nested.flatMap(\.tracks)
        let used = Set(tracks.flatMap { $0.clips.map(\.mediaID) })
        for (now, before) in zip(current.media, snapshot.media) {
            guard now.id == before.id, now.fileName == before.fileName, now.kind == before.kind,
                  now.duration == before.duration, now.hasAudio == before.hasAudio else { return false }
            if used.contains(now.id) && now.audioStreams != before.audioStreams { return false }
        }
        return true
    }
}
