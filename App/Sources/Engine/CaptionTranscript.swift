import EditorCore
import Foundation

/// Caption generation can join continuous speech across edit points. The text
/// editor still needs each word tied to one real clip for lifts and deletes.
enum CaptionTranscript {
    struct Passage {
        let trackID: UUID
        let clips: ArraySlice<(clip: Clip, trackID: UUID)>
        var first: Clip { clips[clips.startIndex].clip }
        var last: Clip { clips[clips.endIndex - 1].clip }
        var duration: Time { last.end - first.start }

        func words(_ file: Transcript) -> [TimelineWord] {
            if clips.count == 1 { return first.timelineWords(file, trackID: trackID) }
            // Apply Core's half-word rule once to the entire source interval.
            // Map each endpoint through the actual clip playing it, including ramps.
            let lo = min(first.sourceRange.start, last.sourceRange.start)
            let hi = max(first.sourceRange.end, last.sourceRange.end)
            let source = Clip(id: first.id, mediaID: first.mediaID, start: lo, duration: hi - lo, sourceStart: lo)
            let reverse = first.reversed
            func playing(_ time: Time) -> Clip {
                var a = clips.startIndex, b = clips.endIndex - 1
                while a < b {
                    let mid = a + (b - a) / 2
                    let piece = clips[mid].clip.sourceRange
                    if reverse ? time <= piece.start : time >= piece.end { a = mid + 1 }
                    else { b = mid }
                }
                return clips[a].clip
            }
            return source.timelineWords(file, trackID: trackID).map { word in
                var result = word
                let a = reverse ? word.end : word.start
                let b = reverse ? word.start : word.end
                let owner = playing(a)
                let start = owner.timelineTime(atSource: a).clamped(owner.start, owner.end)
                let end = playing(b).timelineTime(atSource: b).clamped(start, last.end)
                result.clipID = owner.id
                result.range = TimeRange(start: start, end: end)
                return result
            }.sorted { $0.start < $1.start }
        }
    }

    static func passages(in project: Project) -> [Passage] {
        let pieces = project.transcribedClips()
        var result: [Passage] = []
        var start = 0
        while start < pieces.count {
            var end = start + 1
            while end < pieces.count {
                let a = pieces[end - 1].clip, b = pieces[end].clip
                // A stream switch alone does not interrupt a recording's
                // transcript. A gap, jump or change of direction does.
                guard pieces[end - 1].trackID == pieces[end].trackID, a.mediaID == b.mediaID,
                      a.end == b.start, a.reversed == b.reversed, !a.freeze, !b.freeze,
                      a.sourceTime(at: a.end) == b.sourceTime(at: b.start) else { break }
                end += 1
            }
            result.append(Passage(trackID: pieces[start].trackID, clips: pieces[start..<end]))
            start = end
        }
        return result
    }

    /// Microphone options need membership only. Collapsing overlap in words()
    /// never removes the last occurrence of a recording, so one passage suffices.
    static func spokenRecordings(_ project: Project, files: [UUID: Transcript]) -> Set<UUID> {
        var result = Set<UUID>()
        for passage in passages(in: project) {
            let id = passage.first.mediaID
            guard !result.contains(id), let file = files[id], !passage.words(file).isEmpty else { continue }
            result.insert(id)
        }
        return result
    }

    private struct SourceWord: Hashable {
        let mediaID: UUID
        let index: Int
    }

    static func words(_ project: Project, files: [UUID: Transcript]) -> [TimelineWord] {
        let spans = passages(in: project)
        let joined = spans.filter { $0.clips.count > 1 && files[$0.first.mediaID] != nil }
        // Project.timelineWords indexes earlier word ends once per recording.
        // Mapping each disjoint cut individually rescans the entire prefix.
        var words: [TimelineWord] = []
        if spans.contains(where: { $0.clips.count == 1 && files[$0.first.mediaID] != nil }) {
            words = project.timelineWords(files)
        }
        if !joined.isEmpty {
            // A word crossing a continuous cut must be counted across the
            // whole span, even when neither individual piece contains half.
            if !words.isEmpty {
                let ids = Set(joined.flatMap { $0.clips.map { $0.clip.id } })
                words.removeAll { ids.contains($0.clipID) }
            }
            for passage in joined {
                guard let file = files[passage.first.mediaID] else { continue }
                words += passage.words(file)
            }
            let order = Dictionary(uniqueKeysWithValues: project.tracks.enumerated().map { ($1.id, $0) })
            words.sort { a, b in
                if a.start != b.start { return a.start < b.start }
                if a.trackID != b.trackID { return (order[a.trackID] ?? 0) < (order[b.trackID] ?? 0) }
                return a.index < b.index
            }
        }
        // A muted or trimmed microphone can supply a fragment of the same
        // word already covered by another stream. In start order we need only
        // compare with the occurrence that reaches furthest. A later placement
        // extending beyond it is a real repeat, even if the two overlap.
        var furthest: [SourceWord: Int] = [:]
        var result: [TimelineWord] = []
        for word in words {
            let key = SourceWord(mediaID: word.mediaID, index: word.index)
            if let index = furthest[key] {
                if word.end <= result[index].end { continue }
                if word.start == result[index].start {
                    result[index] = word
                    continue
                }
            }
            furthest[key] = result.count
            result.append(word)
        }
        return result
    }
}
