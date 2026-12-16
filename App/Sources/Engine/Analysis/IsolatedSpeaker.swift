import EditorCore
import Foundation

/// A short-lived invitation to name a group, never a binding for future words.
/// Contains no audio, voice measurements or copy of the transcript.
struct IsolatedSpeaker: Sendable {
    let id = UUID()
    let mediaID: UUID
    let speaker: Int
    let input: String
    let turns: Int
    let route: [MediaAudioStream]
    let identity: MediaFileIdentity

    static func inputs(_ route: [MediaAudioStream], split: Bool) -> [Int: String]? {
        guard split ? route.count == 1 : route.count >= 2,
              Set(route.map(\.trackID)).count == route.count,
              Set(route.map(\.index)).count == route.count else { return nil }
        var names: [Int: String] = [:]
        for stream in route {
            guard stream.trackID != 0, stream.index >= 0, stream.channels == (split ? 2 : 1),
                  SpeakerCapture.individualMic(channels: 1, name: stream.name) else { return nil }
            let track = "Track \(stream.index + 1)"
            let name = stream.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let label = name.isEmpty ? track : "\(track) · \(name)"
            if split { return [0: "\(label) · Left", 1: "\(label) · Right"] }
            names[stream.index] = label
        }
        return names
    }

    /// Only the independent-mic branch can assign the measured words when
    /// two inputs have enough support. Require an exact one-to-one match with
    /// the entire new group, including words outside the current timeline.
    static func offers(before: Transcript, after: Transcript, microphones: [Int: Int],
                       route: [MediaAudioStream], split: Bool, identity: MediaFileIdentity) -> [Int: Self] {
        guard before.mediaID == after.mediaID, before.words.count == after.words.count,
              let names = inputs(route, split: split),
              microphones.keys.allSatisfy({ after.words.indices.contains($0) }) else { return [:] }
        let byMic = Dictionary(grouping: microphones.keys, by: { microphones[$0]! })
        let supported = byMic.filter { $0.value.count >= SpeakerReading.minimumMicWords && names[$0.key] != nil }
        guard supported.count >= 2 else { return [:] }
        var counts: [Int: Int] = [:], turns: [Int: Int] = [:]
        var blocked = Set<Int>()
        var end = Time.zero
        for (i, word) in after.words.enumerated() {
            defer { end = max(end, word.end) }
            guard let speaker = word.speaker else { continue }
            if before.words[i].speaker != nil || before.words[i].speakerCleared == true || word.start < end ||
                (i + 1 < after.words.count && word.end > after.words[i + 1].start) {
                blocked.insert(speaker)
            }
            counts[speaker, default: 0] += 1
            if i == 0 || after.words[i - 1].speaker != speaker || word.start - end >= Time(seconds: 1) {
                turns[speaker, default: 0] += 1
            }
        }
        var result: [Int: Self] = [:]
        for (mic, indices) in supported {
            guard let label = names[mic], let first = indices.first, let speaker = after.words[first].speaker,
                  !blocked.contains(speaker), counts[speaker] == indices.count,
                  after.speakers.indices.contains(speaker), after.speakers[speaker] == "Speaker \(speaker + 1)",
                  indices.allSatisfy({ after.words[$0].speaker == speaker }) else { continue }
            result[speaker] = Self(mediaID: after.mediaID, speaker: speaker, input: label,
                                   turns: turns[speaker] ?? 1, route: route, identity: identity)
        }
        return result
    }
}
