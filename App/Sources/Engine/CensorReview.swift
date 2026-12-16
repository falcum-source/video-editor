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

    /// A merged strip has one decision for all routed streams. An edit
    /// found on only one stream cannot silently be replaced on the others.
    struct Route: Equatable, Sendable {
        let track: String
        let source: TimeRange
        let reversed: Bool
        let streams: [Int]
        let edits: [WordCensor]

        var partial: Bool { !edits.isEmpty && Set(edits.map(\.stream)).count < streams.count }

        func label(part: String? = nil) -> String {
            let indices = streams.map { String($0 + 1) }.joined(separator: ", ")
            return "\(part ?? track) · \(streams.count == 1 ? "Stream" : "Streams") \(indices)"
        }

        var existing: String? {
            guard let first = edits.first else { return nil }
            if edits.allSatisfy({ $0.sound == first.sound }) {
                return first.sound == .custom ? "Project sound" : first.sound.rawValue.capitalized
            }
            return "Mixed edits"
        }

        var warning: String? {
            guard partial, let existing else { return nil }
            let indices = edits.map { String($0.stream + 1) }.joined(separator: ", ")
            return "\(existing) on \(indices) only. A new treatment affects all listed streams."
        }
    }

    struct Decisions: Sendable {
        var choices: [String: WordCensor.Sound] = [:]
        var undecided = Set<String>()

        mutating func choose(_ sound: WordCensor.Sound?, for id: String) {
            choices[id] = sound
            undecided.remove(id)
        }
    }

    var routes: [String: Route] = [:]
    var hits: [TimelineWord] = []
    var previous: [PreviousCensor] = []
    var labels: [String: String] = [:]
    var gaps: [Gap] = []

    func scoped(to id: UUID?) -> Self {
        guard let id else { return self }
        return Self(routes: routes, hits: hits.filter { $0.clipID == id }, previous: previous.filter { $0.clipID == id },
                    labels: labels, gaps: gaps.filter { $0.clipID == id })
    }

    func actions(_ choices: [String: WordCensor.Sound]) -> [String: WordCensor.Sound] {
        var selected: [String: WordCensor.Sound] = [:]
        for hit in hits { selected[hit.id] = choices[hit.id] }
        return selected
    }

    func needsDecision(_ decisions: Decisions) -> Bool {
        !decisions.undecided.isEmpty && hits.contains { decisions.undecided.contains($0.id) }
    }

    /// Preserve deliberate skips as well as replacements, but never transfer
    /// consent to another microphone or to a newly changed audio edit.
    func refreshed(from prior: Self, keeping decisions: Decisions) -> Decisions {
        let old = Dictionary(prior.hits.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let oldMutes = Dictionary(grouping: previous.filter { $0.sound == .mute }, by: \.clipID)
        var next = Decisions()
        for hit in hits {
            let id = hit.id
            guard let route = routes[id] else { continue }
            if let before = old[id], before.text == hit.text, before.range == hit.range,
               before.mediaID == hit.mediaID, before.trackID == hit.trackID, prior.routes[id] == route {
                next.choices[id] = decisions.choices[id]
                if decisions.undecided.contains(id) { next.undecided.insert(id) }
            } else if route.partial {
                next.undecided.insert(id)
            } else if route.edits.isEmpty {
                let wasMuted = oldMutes[hit.clipID]?.contains { $0.timeline.overlaps(hit.range) } == true
                next.choices[id] = wasMuted ? .mute : .bleep
            }
        }
        return next
    }

    /// Some versions omit short cut fragments or compare a whole speech
    /// segment as one word. Flag only audible gaps on the
    /// reviewed microphones. Never invent an edit the engine can't apply.
    mutating func checkCoverage(in project: Project, files: [UUID: Transcript], rules: CaptionCleanup,
                                sourceStreams: [UUID: [Int]]) {
        labels = [:]
        gaps = []
        routes = [:]
        var pending: [String: [Gap]] = [:]
        var uncovered: Set<Gap> = []
        let allowed = Set(rules.allowedWords.map(TranscriptSearch.token))
        let phrases = Dictionary(grouping: rules.extraProfanity.map(TranscriptSearch.tokens).filter {
            $0.count > 1 && !allowed.contains($0.joined()) && !$0.allSatisfy(allowed.contains)
        }, by: { $0[0] })
        func queue(_ gap: Gap, text: String, clipped: Bool) {
            let tokens = TranscriptSearch.tokens(text)
            guard !tokens.isEmpty, clipped || tokens.count > 1 else { return }
            let whole = tokens.joined()
            guard !allowed.contains(whole), !tokens.allSatisfy(allowed.contains) else { return }
            for i in tokens.indices {
                // Keep a user phrase contiguous and inside one timed segment.
                if let choices = phrases[tokens[i]], choices.contains(where: { tokens[i...].starts(with: $0) }) {
                    uncovered.insert(gap)
                    return
                }
                if !allowed.contains(tokens[i]) { pending[tokens[i], default: []].append(gap) }
            }
            if clipped, tokens.count > 1 { pending[whole, default: []].append(gap) }
        }

        let byClip = Dictionary(grouping: hits, by: \.clipID)
        let audible = Set(project.tracks.filter { !project.mixPaths(for: $0).isEmpty }.map(\.id))
        for (clip, trackID) in project.transcribedClips() {
            guard !clip.freeze, let file = files[clip.mediaID], let track = project.track(trackID) else { continue }
            let streams = project.censorStreams(clip, sourceStreams: sourceStreams)
            guard !streams.isEmpty else { continue }
            let source = clip.sourceRange
            let clipHits = byClip[clip.id] ?? []
            let matches = Dictionary(clipHits.map { ($0.index, $0.id) }, uniquingKeysWith: { first, _ in first })
            let edits = Dictionary(grouping: (clip.censors ?? []).filter { streams.contains($0.stream) }, by: \.source)
            for hit in clipHits where file.words.indices.contains(hit.index) {
                let heard = file.words[hit.index].range
                routes[hit.id] = Route(track: track.name, source: heard, reversed: clip.reversed, streams: streams,
                                       edits: (edits[heard] ?? []).sorted { $0.stream < $1.stream })
            }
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
                queue(gap, text: word.text, clipped: clipped)
            }
        }
        // Ask Core once for all distinct tokens. The local one-flick slots
        // are lookup indices only, never clip times or proposed audio edits.
        if !pending.isEmpty {
            let probes = pending.keys.enumerated().map { index, token in
                TranscribedWord(text: token, start: Time(flicks: Int64(index)), duration: Time(flicks: 1))
            }
            for match in Project.profanityRanges(probes, cleanup: rules) {
                let index = Int(match.start.flicks)
                guard probes.indices.contains(index), let affected = pending[probes[index].text] else { continue }
                uncovered.formUnion(affected)
            }
        }
        gaps = uncovered.sorted { ($0.start, $0.track, $0.end) < ($1.start, $1.track, $1.end) }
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
