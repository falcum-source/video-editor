import EditorCore
import Foundation

/// A speaker audition always plays the original recording forward. The timeline
/// identifies the occurrence and its trim, never the audio mix to render.
struct SpeakerPassage: Equatable, Sendable {
    let mediaID: UUID
    let range: TimeRange
    let streams: [Int]

    /// A one-play subset of the saved transcript route. Bind the menu choice to
    /// the recording and the entire saved route, not just an index or mic name.
    struct Solo: Equatable, Sendable {
        private let mediaID: UUID
        private let fileName: String
        private let route: [MediaAudioStream]
        let stream: MediaAudioStream

        static func choices(item: MediaItem, saved: [Int]?) -> [Solo] {
            guard let saved, saved.count > 1, Set(saved).count == saved.count,
                  !item.fileName.isEmpty, item.hasFile, item.hasAudio else { return [] }
            let tracks = saved.sorted().compactMap { item.audioStream($0) }
            guard tracks.count == saved.count, Set(tracks.map(\.trackID)).count == tracks.count,
                  tracks.allSatisfy({ (0..<item.audioStreamCount).contains($0.index) && $0.trackID != 0 })
            else { return [] }
            return tracks.map { Solo(mediaID: item.id, fileName: item.fileName, route: tracks, stream: $0) }
        }
    }

    enum Failure: LocalizedError {
        case selection, changed, missingRoute, censored, unavailable

        var errorDescription: String? {
            switch self {
            case .selection: return "Select consecutive words from one clip or recording."
            case .changed: return "The recording or microphone tracks changed. Check the source file and relink it if needed."
            case .missingRoute: return "This recording has several tracks and no saved microphone choice. Choose microphones and transcribe it again to preview words."
            case .censored: return "This passage contains censored audio. Use timeline playback to hear the edited version."
            case .unavailable: return "Couldn’t play this passage. Check that the recording is available."
            }
        }
    }

    init(root: Project, project: Project, transcript: Transcript, source: UUID?, timeline: [TimelineWord],
         selection: ClosedRange<Int>, saved: [Int]?, trackIDs: [Int], solo: Solo? = nil) throws {
        let id = transcript.mediaID
        guard let item = root.mediaItem(id), item.hasAudio, item.hasFile, !item.fileName.isEmpty,
              item == project.mediaItem(id), !trackIDs.isEmpty else { throw Failure.changed }
        if saved == nil && (trackIDs.count > 1 || item.audioStreamCount > 1) { throw Failure.missingRoute }
        let route = saved ?? [0]
        guard !route.isEmpty, Set(route).count == route.count, trackIDs.count == item.audioStreamCount,
              Set(trackIDs).count == trackIDs.count, route.allSatisfy({ index in
                  trackIDs.indices.contains(index) && trackIDs[index] != 0 && item.audioStream(index)?.trackID == trackIDs[index]
              }) else { throw Failure.changed }

        guard selection.lowerBound >= 0 else { throw Failure.selection }
        let indices: ClosedRange<Int>
        var bounds = TimeRange(start: .zero, duration: item.duration)
        if let source {
            guard source == id else { throw Failure.selection }
            indices = selection
        } else {
            guard selection.upperBound < timeline.count else { throw Failure.selection }
            let first = timeline[selection.lowerBound]
            guard let track = project.track(first.trackID),
                  let clip = track.clips.first(where: { $0.id == first.clipID }),
                  clip.mediaID == id, clip.isEnabled, !clip.freeze else { throw Failure.changed }
            // An overlap, omitted word, repeat or jump between edits cannot
            // safely be replaced by the union of its endpoints in the file.
            let step = clip.reversed ? -1 : 1
            for (offset, word) in timeline[selection].enumerated() {
                guard word.mediaID == id, word.clipID == clip.id, word.trackID == track.id,
                      transcript.words.indices.contains(word.index),
                      word.index == first.index + step * offset,
                      transcript.words[word.index].text == word.text else { throw Failure.selection }
            }
            let last = timeline[selection.upperBound].index
            indices = min(first.index, last)...max(first.index, last)
            bounds = clip.sourceRange
        }
        guard indices.upperBound < transcript.words.count else { throw Failure.selection }
        let words = transcript.words[indices]
        guard let first = words.first, let end = words.map(\.end).max() else { throw Failure.selection }
        let start = max(first.start, bounds.start, .zero)
        let stop = min(end, bounds.end, item.duration)
        guard start < stop else { throw Failure.selection }
        let range = TimeRange(start: start, end: stop)
        // A different strip, a repeated take or a nested sequence may be
        // protecting this word. Never expose the raw recording through review.
        let aliases = Set(root.media.filter { $0.fileName == item.fileName }.map(\.id))
        for clip in root.everyClip where aliases.contains(clip.mediaID) {
            if clip.censors?.contains(where: { $0.source.overlaps(range) }) == true { throw Failure.censored }
        }
        self.mediaID = id
        self.range = range
        if let solo {
            guard Solo.choices(item: item, saved: saved).contains(solo) else { throw Failure.changed }
            streams = [solo.stream.index]
        } else {
            streams = route.sorted()
        }
    }
}
