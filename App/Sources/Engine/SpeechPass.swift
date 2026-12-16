import EditorCore
import Foundation

/// A recognizer can revise its current phrase or start over after a pause. A new
/// hypothesis replaces the overlapping suffix, never a disjoint earlier phrase.
/// Only used within one audio file. The serial recognizer queue owns this state.
struct SpeechPass {
    static func chunks(for duration: Time) -> [TranscriptionChunk] {
        Project.transcriptionChunks(duration: duration, maxLength: Time(seconds: 15), overlap: Time(seconds: 2))
    }

    /// Even a successful task can omit whole phrases. Check the spaces between
    /// words too, so a word carried over from the previous overlap cannot hide
    /// the remaining audio. The caller checks for speech before any local retry.
    static func recoveryChunks(duration: Time, words: [TranscribedWord],
                               onDevice: Bool = false, firstPassMayHaveSpeech: Bool = true,
                               finalChunk: Bool = false) -> [TranscriptionChunk] {
        var result: [TranscriptionChunk] = []
        var cursor = Time.zero
        func consider(until end: Time) {
            let length = min(end, duration) - cursor
            let minimum = Time(seconds: 4)
            // The last request may be only a few seconds long. A closing word
            // can leave less than four seconds for the rest of the sentence.
            // At most two shorter requests per recording, local only. The
            // normal speech check still applies and quiet boosting needs 4 s.
            let shortEdge = finalChunk && onDevice && firstPassMayHaveSpeech && !words.isEmpty &&
                (cursor == .zero || end == duration) && length >= Time(seconds: 2)
            guard length >= minimum || shortEdge else { return }
            for var chunk in Project.transcriptionChunks(duration: length, maxLength: Time(seconds: 6),
                                                          overlap: Time(seconds: 1)) {
                // A final 4–6 s piece cannot be shortened. The local gate can
                // still retry it if it is going to change the audio level.
                guard chunk.range.duration < duration || (onDevice && !firstPassMayHaveSpeech && words.isEmpty) else { continue }
                // A 6 s split can leave only 1–4 s at the end of a long
                // unrecognised stretch. For a quiet local pass, borrow context
                // from within that same gap to meet the boost gate. Keep the
                // original ownership boundary and never cross a recognised word.
                // Loud words elsewhere in the first pass say nothing about
                // the level inside this gap. Test that locally before retrying.
                if onDevice && length >= minimum && chunk.range.duration < minimum {
                    chunk.range = TimeRange(start: chunk.range.end - minimum, duration: minimum)
                }
                chunk.range.start += cursor
                chunk.owned.start += cursor
                result.append(chunk)
            }
        }
        for word in words {
            consider(until: word.start)
            cursor = max(cursor, word.end)
        }
        consider(until: duration)
        return result
    }

    /// Keep a lone word from an adjacent chunk's overlap from masking a longer gap.
    static func possibleGaps(_ samples: [Float], sampleRate: Double, window: TimeRange) -> [TimeRange] {
        // Rounding to PCM frames can run past the next word by a fraction of a
        // sample. Such a sliver must not mark a missing phrase as covered.
        func range(_ span: Range<Int>) -> TimeRange {
            let start = window.start + Time(seconds: Double(span.lowerBound) / sampleRate)
            let end = window.start + Time(seconds: Double(span.upperBound) / sampleRate)
            return TimeRange(start: start, end: min(end, window.end))
        }
        let half = samples.count / 2
        // Even a short final prefix can include a word from the adjacent
        // request. Split when each half can meet the one-second threshold.
        let spans = samples.count >= Int(sampleRate * 2) ? [0..<half, half..<samples.count] : [0..<samples.count]
        let detected: [TimeRange] = spans.compactMap { span in
            guard SpeechPresence.analyze(Array(samples[span]), sampleRate: sampleRate).mayHaveSpeech else { return nil }
            return range(span)
        }
        // A short utterance can straddle the split and fall under the one-second
        // speech threshold on both sides.
        if detected.isEmpty, spans.count > 1, SpeechPresence.analyze(samples, sampleRate: sampleRate).mayHaveSpeech {
            return [range(samples.indices)]
        }
        return detected
    }

    /// Wait until adjacent chunks and local retries are merged before judging
    /// which gaps remain. Preserve all of them for checking against saved words.
    static func unresolvedGaps(_ gaps: [TimeRange], after words: [TranscribedWord]) -> [TimeRange] {
        var cursor = 0
        return gaps.sorted { $0.start < $1.start }.filter { range in
            while cursor < words.count && words[cursor].end <= range.start { cursor += 1 }
            return cursor == words.count || words[cursor].start >= range.end
        }
    }

    /// Automatic can listen to the full mix after getting no words from
    /// the voice tracks. A closing word on the mix doesn't resolve earlier
    /// speech flagged on a microphone. Keep the short windows separate until
    /// after the retry, so a word in one doesn't erase its neighbours.
    static func listeningGaps(_ found: [TimeRange], earlier: [TimeRange], words: [TranscribedWord]) -> [TimeRange] {
        guard !earlier.isEmpty else { return found }
        return (words.isEmpty ? earlier : unresolvedGaps(earlier, after: words)) + found
    }

    /// Overlapping requests can flag the same missing phrase twice. Merge
    /// their timeline intervals for review only, keeping the stronger evidence
    /// separate when protecting a saved transcript.
    static func reviewGaps(_ ranges: [TimeRange], duration: Time) -> [TimeRange] {
        var result: [TimeRange] = []
        for gap in ranges.sorted(by: { $0.start < $1.start }) {
            let start = max(.zero, gap.start), end = min(duration, gap.end)
            guard end > start else { continue }
            if let last = result.last, start <= last.end {
                result[result.count - 1] = TimeRange(start: last.start, end: max(last.end, end))
            } else {
                result.append(TimeRange(start: start, end: end))
            }
        }
        return result
    }

    static func recovered(_ pieces: [(chunk: TranscriptionChunk, words: [TranscribedWord])],
                          retaining original: [TranscribedWord], duration: Time) -> [TranscribedWord] {
        guard !pieces.isEmpty else { return original }
        let jitter = Time(seconds: 0.15)
        var index = 0
        var previousEnd = Time.zero
        var additions: [TranscribedWord] = []
        for var word in join(pieces) {
            while index < original.count, original[index].start <= word.start {
                previousEnd = max(previousEnd, original[index].end)
                index += 1
            }
            guard word.start >= previousEnd, word.start < duration else { continue }
            if index > 0, word.start - original[index - 1].start <= jitter,
               token(original[index - 1]) == token(word) { continue }
            var limit = duration
            if index < original.count {
                let next = original[index]
                if next.start - word.start <= jitter, token(next) == token(word) { continue }
                limit = min(next.start, limit)
            }
            if word.end > limit {
                guard word.end - limit <= jitter,
                      word.duration.scaled(by: 0.5) <= limit - word.start else { continue }
                word.duration = limit - word.start
            }
            additions.append(word)
        }
        return (original + additions).sorted { $0.start < $1.start }
    }

    private(set) var words: [TranscribedWord] = []

    mutating func receive(_ hypothesis: [TranscribedWord]) {
        guard let first = hypothesis.first else { return }
        // A small timestamp revision of the first word is not a new utterance.
        let cutoff = first.start - Time(seconds: 0.25)
        words.removeAll {
            $0.end > first.start || $0.start >= first.start ||
            ($0.start >= cutoff && Self.token($0) == Self.token(first))
        }
        words.append(contentsOf: hypothesis)
    }

    private static func token(_ word: TranscribedWord) -> String {
        word.text.lowercased().trimmingCharacters(in: .punctuationCharacters)
    }

    /// Retain words heard on only one side of an overlap. Two recognitions can
    /// place the same word on opposite sides of the nominal ownership boundary.
    static func join(_ pieces: [(chunk: TranscriptionChunk, words: [TranscribedWord])]) -> [TranscribedWord] {
        var result: [TranscribedWord] = []
        let jitter = Time(seconds: 0.15)
        for (chunk, local) in pieces {
            var tail = result.count
            while tail > 0 && result[tail - 1].end >= chunk.range.start - jitter { tail -= 1 }
            let previous = result.count
            var consumed = Set<Int>()
            for var word in local {
                word.start += chunk.range.start
                let middle = word.start + word.duration.scaled(by: 0.5)
                let match = (tail..<previous).first { i in
                    guard !consumed.contains(i) else { return false }
                    let old = result[i]
                    let overlap = min(word.end, old.end) - max(word.start, old.start)
                    let shorter = min(old.duration, word.duration)
                    if overlap > shorter.scaled(by: 0.5) { return true }
                    return abs((old.start - word.start).flicks) <= jitter.flicks && token(old) == token(word)
                }
                if let match {
                    consumed.insert(match)
                    if chunk.owned.contains(middle) { result[match] = word }
                } else {
                    result.append(word)
                }
            }
            if tail < previous { result[tail...].sort { $0.start < $1.start } }
        }
        return result
    }
}
