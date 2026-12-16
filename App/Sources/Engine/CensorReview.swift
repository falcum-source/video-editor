import EditorCore
import Foundation

/// Keep the decisions for the whole sequence while the user inspects a
/// single clip. Only visible matches may be submitted to Auto censor.
struct CensorReview: Sendable {
    struct Gap: Sendable, Hashable {
        let clipID: UUID
        let track: String
        let start: Time
        let end: Time
    }

    private struct Segment: Hashable {
        let range: TimeRange
        let text: String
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

    /// Some versions omit short cut fragments or compare a whole speech
    /// segment as one word. Flag only audible gaps on the
    /// reviewed microphones. Never invent an edit the engine can't apply.
    mutating func checkCoverage(in project: Project, files: [UUID: Transcript], rules: CaptionCleanup,
                                sourceStreams: [UUID: [Int]]) {
        labels = [:]
        gaps = []
        var seen: Set<Gap> = []
        let allowed = Set(rules.allowedWords.map(TranscriptSearch.token))
        let phrases = rules.extraProfanity.map(TranscriptSearch.tokens).filter {
            $0.count > 1 && !allowed.contains($0.joined())
        }
        func missedPhrase(_ text: String) -> Bool {
            let tokens = TranscriptSearch.tokens(text)
            guard tokens.count > 1, !allowed.contains(tokens.joined()) else { return false }
            if tokens.contains(where: rules.isProfane) { return true }
            // Keep a user phrase contiguous and inside one timed segment.
            for phrase in phrases where phrase.count <= tokens.count {
                for i in 0...(tokens.count - phrase.count) where tokens[i...].starts(with: phrase) { return true }
            }
            return false
        }

        let byClip = Dictionary(grouping: hits, by: \.clipID)
        let audible = Set(project.tracks.filter { !project.mixPaths(for: $0).isEmpty }.map(\.id))
        for (clip, trackID) in project.transcribedClips() {
            guard !clip.freeze, let file = files[clip.mediaID], let track = project.track(trackID) else { continue }
            let streams = project.censorStreams(clip, sourceStreams: sourceStreams)
            guard !streams.isEmpty else { continue }
            let source = clip.sourceRange
            let clipHits = byClip[clip.id] ?? []
            let matches = Dictionary(uniqueKeysWithValues: clipHits.map { ($0.index, $0.id) })
            // One returned hit may represent identical recognizer entries. Use the
            // untrimmed recording range so a cut can't merge distinct segments.
            let covered = Set(clipHits.compactMap { hit -> Segment? in
                guard file.words.indices.contains(hit.index) else { return nil }
                return Segment(range: file.words[hit.index].range, text: hit.text)
            })
            for (index, word) in file.words.enumerated() {
                if word.start >= source.end { break }
                guard word.end > source.start, word.duration > .zero else { continue }
                let clipped = word.start < source.start || word.end > source.end
                guard clipped || word.text.contains(where: \.isWhitespace) else { continue }
                let from = max(source.start, word.start), to = min(source.end, word.end)
                guard from < to else { continue }
                if let id = matches[index] {
                    guard clipped else { continue }
                    let begins = clip.reversed ? word.end == to : word.start == from
                    let ends = clip.reversed ? word.start == from : word.end == to
                    let part = begins ? "Word start" : ends ? "Word end" : "Mid-word"
                    labels[id] = "\(track.name) · \(part)"
                    continue
                }
                guard audible.contains(trackID), !covered.contains(Segment(range: word.range, text: word.text)),
                      (clipped && rules.isProfane(word.text)) || missedPhrase(word.text),
                      streams.contains(where: { stream in
                          !(clip.censors ?? []).contains {
                              $0.stream == stream && $0.source.start <= from && $0.source.end >= to
                                  && ($0.sound == .mute || $0.sound == .bleep)
                          }
                      }) else { continue }
                let a = clip.timelineTime(atSource: from).clamped(clip.start, clip.end)
                let b = clip.timelineTime(atSource: to).clamped(clip.start, clip.end)
                guard a != b else { continue }
                let gap = Gap(clipID: clip.id, track: track.name, start: min(a, b), end: max(a, b))
                if seen.insert(gap).inserted { gaps.append(gap) }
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
