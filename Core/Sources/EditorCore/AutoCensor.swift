import Foundation

/// Source timing survives moving, cutting, stretching and reversing the clip.
public struct WordCensor: Hashable, Codable, Sendable {
    public enum Sound: String, Codable, Sendable, CaseIterable { case bleep, mute, reverse, custom }
    public let source: TimeRange
    public let stream: Int
    public let sound: Sound
    public let pitch: Double
    public let level: Double
    /// Signed mono PCM16 little endian at 24 kHz. Only the replacement, never the entire media item.
    public var replacement: Data? = nil
    public static let rate = 24_000.0

    public static func encode(_ samples: [Float], reverse: Bool) -> Data {
        var bytes = Data(capacity: samples.count * 2)
        for i in samples.indices {
            let value = samples[reverse ? samples.count - 1 - i : i]
            let bits = UInt16(bitPattern: Int16((min(1, max(-1, value.isFinite ? value : 0)) * 32767).rounded()))
            bytes.append(UInt8(truncatingIfNeeded: bits))
            bytes.append(UInt8(bits >> 8))
        }
        return bytes
    }

    /// Decode before starting the audio tap. No Data indexing or allocation inside the audio callback.
    public func decoded() -> [Float] {
        guard let bytes = replacement else { return [] }
        return stride(from: bytes.startIndex, to: bytes.endIndex - 1, by: 2).map { i in
            let bits = UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8)
            return Float(Int16(bitPattern: bits)) / 32767
        }
    }

    public func interval(in clip: Clip) -> TimeRange? {
        guard source.overlaps(clip.sourceRange), !clip.freeze else { return nil }
        let a = clip.timelineTime(atSource: max(source.start, clip.sourceRange.start))
        let b = clip.timelineTime(atSource: min(source.end, clip.sourceRange.end))
        return TimeRange(start: min(a, b), end: max(a, b))
    }

    /// The caller supplies seconds relative to the beginning of this interval.
    public func gains(elapsed: Double, duration: Double, samples: [Float] = []) -> (original: Float, tone: Float) {
        let mix = min(1, max(0, min(elapsed, duration - elapsed) / 0.003))
        let value: Double
        switch sound {
        case .mute: value = 0
        case .bleep: value = sin(2 * .pi * pitch * elapsed)
        case .custom, .reverse:
            guard !samples.isEmpty, duration > 0 else { return (Float(1 - mix), 0) }
            let position = min(1, max(0, elapsed / duration)) * Double(samples.count - 1)
            let i = Int(position)
            let a = Double(samples[i]), b = Double(samples[min(i + 1, samples.count - 1)])
            value = a + (b - a) * (position - Double(i))
        }
        return (Float(1 - mix), Float(level * mix * value))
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
                                    cleanup: CaptionCleanup, pitch: Double, level: Double,
                                    replacements: [String: [Int: Data]] = [:]) throws {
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
                            let pcm = replacements[hit.id]?[stream]
                            if sound == .reverse || sound == .custom {
                                guard let pcm, !pcm.isEmpty, pcm.count.isMultiple(of: 2) else { throw EditError.noSound }
                            }
                            edits.removeAll { $0.source == source && $0.stream == stream }
                            edits.append(WordCensor(source: source, stream: stream, sound: sound,
                                                    pitch: min(4000, max(100, pitch)), level: min(1, max(0, level)),
                                                    replacement: pcm))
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
