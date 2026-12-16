import EditorCore
import Foundation

/// Keep the decisions for the whole sequence while the user inspects a
/// single clip. Only visible matches may be submitted to Auto censor.
struct CensorReview: Sendable {
    struct Gap: Sendable {
        let clipID: UUID
        let track: String
        let start: Time
        let end: Time
    }

    var hits: [TimelineWord] = []
    var previous: [PreviousCensor] = []
    var labels: [String: String] = [:]
    var gaps: [Gap] = []

    func scoped(to id: UUID?) -> Self {
        guard let id else { return self }
        return Self(hits: hits.filter { $0.clipID == id }, previous: previous.filter { $0.clipID == id },
                    labels: labels, gaps: gaps.filter { $0.clipID == id })
    }

    func actions(_ choices: [String: WordCensor.Sound]) -> [String: WordCensor.Sound] {
        var selected: [String: WordCensor.Sound] = [:]
        for hit in hits { selected[hit.id] = choices[hit.id] }
        return selected
    }

    /// Compare real review results with the source intervals at cuts. Some
    /// versions omit fragments shorter than half a word. Never invent a hit
    /// the edit engine couldn't validate, or warn about another microphone.
    mutating func checkCuts(in project: Project, files: [UUID: Transcript], rules: CaptionCleanup,
                            sourceStreams: [UUID: [Int]]) {
        labels = [:]
        gaps = []
        let byClip = Dictionary(grouping: hits, by: \.clipID)
        let audible = Set(project.tracks.filter { !project.mixPaths(for: $0).isEmpty }.map(\.id))
        for (clip, trackID) in project.transcribedClips() {
            guard !clip.freeze, let file = files[clip.mediaID], let track = project.track(trackID) else { continue }
            let streams = project.censorStreams(clip, sourceStreams: sourceStreams)
            guard !streams.isEmpty else { continue }
            let source = clip.sourceRange
            let matches = Dictionary(uniqueKeysWithValues: (byClip[clip.id] ?? []).map { ($0.index, $0.id) })
            for (index, word) in file.words.enumerated() {
                if word.start >= source.end { break }
                guard word.end > source.start, word.duration > .zero,
                      word.start < source.start || word.end > source.end else { continue }
                let from = max(source.start, word.start), to = min(source.end, word.end)
                guard from < to else { continue }
                if let id = matches[index] {
                    let begins = clip.reversed ? word.end == to : word.start == from
                    let ends = clip.reversed ? word.start == from : word.end == to
                    let part = begins ? "Word start" : ends ? "Word end" : "Mid-word"
                    labels[id] = "\(track.name) · \(part)"
                    continue
                }
                guard audible.contains(trackID), rules.isProfane(word.text),
                      streams.contains(where: { stream in
                          !(clip.censors ?? []).contains {
                              $0.stream == stream && $0.source.start <= from && $0.source.end >= to
                                  && ($0.sound == .mute || $0.sound == .bleep)
                          }
                      }) else { continue }
                let a = clip.timelineTime(atSource: from).clamped(clip.start, clip.end)
                let b = clip.timelineTime(atSource: to).clamped(clip.start, clip.end)
                guard a != b else { continue }
                gaps.append(Gap(clipID: clip.id, track: track.name, start: min(a, b), end: max(a, b)))
            }
        }
        gaps.sort { $0.start < $1.start }
    }
}

extension CensorReview {
    /// Auto censor changes the timed text in place. Keep the default name
    /// produced by insertTitle/setTitle in sync, including in the media bin.
    /// Never replace a custom media name or an explicit clip label.
    static func syncCaptionNames(from original: Project, to project: inout Project) {
        func generated(_ text: String) -> String {
            let first = text.split(whereSeparator: \.isNewline).first ?? ""
            return first.isEmpty ? "Title" : String(first.prefix(40))
        }

        // This transaction only changes existing clips, never their order.
        var names: [UUID: [String: String]] = [:]
        for (before, after) in zip(original.tracks, project.tracks) where before.id == after.id {
            for (a, b) in zip(before.clips, after.clips) {
                guard a.id == b.id, a.mediaID == b.mediaID, let old = a.title, !old.words.isEmpty,
                      let new = b.title, old.text != new.text else { continue }
                let prior = generated(old.text), masked = generated(new.text)
                guard prior != masked else { continue }
                // Copies can share title media but mask different words.
                // Neither partial label is then safe as their shared name.
                if let other = names[a.mediaID]?[prior], other != masked {
                    names[a.mediaID]?[prior] = "Title"
                } else {
                    names[a.mediaID, default: [:]][prior] = masked
                }
            }
        }
        guard !names.isEmpty else { return }
        for i in project.media.indices where project.media[i].kind == .title {
            if let masked = names[project.media[i].id]?[project.media[i].name] {
                project.media[i].name = masked
            }
        }
    }
}
