import Foundation

/// Source timing survives moving, cutting, stretching and reversing the clip.
public struct WordCensor: Hashable, Codable, Sendable {
    public enum Sound: String, Codable, Sendable, CaseIterable { case bleep, mute }
    public let source: TimeRange
    public let stream: Int
    public let sound: Sound
    public let pitch: Double
    public let level: Double

    public func interval(in clip: Clip) -> TimeRange? {
        guard source.overlaps(clip.sourceRange), !clip.freeze else { return nil }
        let a = clip.timelineTime(atSource: max(source.start, clip.sourceRange.start))
        let b = clip.timelineTime(atSource: min(source.end, clip.sourceRange.end))
        return TimeRange(start: min(a, b), end: max(a, b))
    }

    /// The caller supplies seconds relative to the beginning of this interval.
    public func gains(elapsed: Double, duration: Double) -> (original: Float, tone: Float) {
        let mix = min(1, max(0, min(elapsed, duration - elapsed) / 0.003))
        let tone = sound == .mute ? 0 : level * mix * sin(2 * .pi * pitch * elapsed)
        return (Float(1 - mix), Float(tone))
    }
}

extension Project {
    /// Unknown multi-stream layouts stay untouched. Let the user confirm the mic before touching these.
    public func censorStreams(_ clip: Clip) -> [Int] {
        guard let item = mediaItem(clip.mediaID) else { return [] }
        let streams = audioStreams(of: clip)
        return item.audioStreamCount > 1 ? streams.filter(item.likelyVoiceStreams.contains) : streams
    }

    public func censorHits(_ transcripts: [UUID: Transcript], cleanup: CaptionCleanup, clipID: UUID? = nil) -> [TimelineWord] {
        let eligible = Set(transcribedClips().compactMap { pair -> UUID? in
            guard clipID == nil || pair.clip.id == clipID, !censorStreams(pair.clip).isEmpty else { return nil }
            return pair.clip.id
        })
        return timelineWords(transcripts).filter {
            eligible.contains($0.clipID) && !$0.range.isEmpty && cleanup.isProfane($0.text)
        }
    }

    /// Validate every word against the current transcript and apply the reviewed choices atomically.
    public mutating func autoCensor(_ transcripts: [UUID: Transcript], choices: [String: WordCensor.Sound],
                                    cleanup: CaptionCleanup, pitch: Double, level: Double) throws {
        let hits = censorHits(transcripts, cleanup: cleanup).filter { choices[$0.id] != nil }
        guard !hits.isEmpty, hits.count == choices.count, pitch.isFinite, level.isFinite else { throw EditError.outOfRange }
        let groups = Dictionary(grouping: hits, by: \.clipID)
        var updated = self
        for t in tracks.indices {
            for c in tracks[t].clips.indices {
                let clip = tracks[t].clips[c]
                if let matches = groups[clip.id], let words = transcripts[clip.mediaID]?.words {
                    guard !tracks[t].locked else { throw EditError.trackLocked }
                    var edits = clip.censors ?? []
                    for hit in matches {
                        guard let sound = choices[hit.id] else { continue }
                        let source = words[hit.index].range
                        for stream in censorStreams(clip) {
                            edits.removeAll { $0.source == source && $0.stream == stream }
                            edits.append(WordCensor(source: source, stream: stream, sound: sound,
                                                    pitch: min(4000, max(100, pitch)), level: min(1, max(0, level))))
                        }
                    }
                    updated.tracks[t].clips[c].censors = edits
                }
                // Only timed captions. Ordinary titles may share the same spelling by coincidence.
                guard cleanup.profanity != .off, var title = clip.title, !title.words.isEmpty else { continue }
                let tokens = TitleContent.wordRanges(in: title.text)
                guard tokens.count == title.words.count else { continue }
                var text = title.text
                for i in tokens.indices.reversed() {
                    let token = String(title.text[tokens[i]])
                    let word = title.words[i]
                    let span = TimeRange(start: clip.timelineTime(atSource: word.start),
                                         end: clip.timelineTime(atSource: word.end))
                    guard cleanup.isProfane(token), hits.contains(where: {
                        $0.range.overlaps(span) && $0.text.filter(\.isLetter).lowercased() == token.filter(\.isLetter).lowercased()
                    }) else { continue }
                    guard !tracks[t].locked else { throw EditError.trackLocked }
                    let masked = cleanup.masked(token)
                    text.replaceSubrange(tokens[i], with: masked)
                    title.words[i].text = masked
                }
                title.text = text
                updated.tracks[t].clips[c].title = title
            }
        }
        self = updated
    }
}
