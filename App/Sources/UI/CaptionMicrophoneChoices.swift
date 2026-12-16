import EditorCore
import Foundation

/// Choices last only for this caption sheet. Never carry indices across a replacement file.
struct CaptionMicrophoneChoices {
    private struct Pick {
        let fileName: String
        let streams: [MediaAudioStream]?
        var selected: Set<Int>
    }
    private var picks: [UUID: Pick] = [:]

    static func pending(in project: Project) -> [MediaItem] {
        let ids = Set(project.transcribedClips().map { $0.clip.mediaID })
        return project.media.filter { ids.contains($0.id) && $0.hasFile && $0.audioStreams == nil }
    }

    static func recordings(in project: Project) -> [MediaItem] {
        var seen = Set<UUID>()
        return project.transcribedClips().compactMap { source in
            let id = source.clip.mediaID
            guard seen.insert(id).inserted, let item = project.mediaItem(id), item.audioStreamCount > 1 else {
                return nil
            }
            return item
        }
    }

    func selection(_ item: MediaItem) -> Set<Int>? {
        guard let pick = picks[item.id], pick.fileName == item.fileName, pick.streams == item.audioStreams else {
            return nil
        }
        return pick.selected
    }

    mutating func reset(_ id: UUID) { picks[id] = nil }

    mutating func toggle(_ index: Int, for item: MediaItem, automatic: Set<Int>) {
        guard (0..<item.audioStreamCount).contains(index) else { return }
        var indices = selection(item) ?? automatic
        if !indices.insert(index).inserted { indices.remove(index) }
        guard !indices.isEmpty else { return }
        picks[item.id] = Pick(fileName: item.fileName, streams: item.audioStreams, selected: indices)
    }

    func resolved(in project: Project, missing: Set<UUID>) -> [UUID: Set<Int>]? {
        var result: [UUID: Set<Int>] = [:]
        for id in picks.keys where missing.contains(id) {
            guard let item = project.mediaItem(id), let indices = selection(item) else { return nil }
            result[id] = indices
        }
        return result
    }
}

/// A stereo opt-in belongs to a specific recording and physical track. Keep
/// the channels out of the stream indices used by transcription and censoring.
struct CaptionStereoInput: Identifiable, Hashable {
    let id: UUID
    let name: String
    let fileName: String
    let stream: MediaAudioStream

    init?(_ item: MediaItem, hasTranscript: Bool, saved: [Int]?, selection: Set<Int>?, automatic: Set<Int>) {
        let indices = hasTranscript ? (saved ?? Array(automatic)) : Array(selection ?? automatic)
        guard indices.count == 1, let index = indices.first, let track = item.audioStream(index),
              track.index == index, track.channels == 2, track.trackID != 0 else { return nil }
        id = item.id
        name = item.name
        fileName = item.fileName
        stream = track
    }
}
