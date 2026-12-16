import EditorCore
import Foundation

/// A recognizer can revise its current phrase or start over after a pause. A new
/// hypothesis replaces the overlapping suffix, never a disjoint earlier phrase.
/// Only used within one audio file. The serial recognizer queue owns this state.
struct SpeechPass {
    /// Absolute timeline time. Progress fractions also include overlap,
    /// mixing and alternate routes, so cannot be converted to timecodes.
    struct Window: Equatable, Sendable {
        let range: TimeRange
        let checking: Bool
    }

    static func chunks(for duration: Time) -> [TranscriptionChunk] {
        Project.transcriptionChunks(duration: duration, maxLength: Time(seconds: 15), overlap: Time(seconds: 2))
    }

    /// Music can look like speech. Stop after six unsuccessful local
    /// retries, but allow one more screened window after a fully silent
    /// request separates that music from a later conversation.
    struct RetryBudget {
        private var available = 6
        private var usedRestart = false
        private var stalled = false
        var canRetry: Bool { !stalled && available > 0 }

        mutating func observeSilence(_ presence: SpeechPresence) {
            guard presence.isSilent, presence.seconds >= 10, available == 0,
                  !stalled, !usedRestart else { return }
            available = 1
            usedRestart = true
        }

        mutating func beginRetry() -> Bool {
            guard canRetry else { return false }
            available -= 1
            return true
        }

        mutating func heardWords() { available = 6 }
        mutating func timedOut() { stalled = true }
    }

    /// Even a successful task can omit whole phrases. Check the spaces between
    /// words too, so a word carried over from the previous overlap cannot hide
    /// the remaining audio. The caller checks for speech before any local retry.
    static func recoveryChunks(duration: Time, words: [TranscribedWord],
                               onDevice: Bool = false, firstPassMayHaveSpeech: Bool = true,
                               finalChunk: Bool = false, leadingOverlap: Time = .zero) -> [TranscriptionChunk] {
        var result: [TranscriptionChunk] = []
        var cursor = Time.zero
        func consider(until end: Time) {
            let length = min(end, duration) - cursor
            let minimum = Time(seconds: 4)
            // The last request may be only a few seconds long. A closing word
            // can leave less than four seconds for the rest of the sentence.
            // At most two short windows per recording. A server-only
            // language still needs local gap review, never a second upload.
            // A carry-over word in the first two seconds can make the only
            // unheard opening look like an interior gap. Never retry the
            // word itself or add a second short opening to the request.
            let opening = result.isEmpty && cursor <= max(.zero, leadingOverlap)
            let shortEdge = finalChunk && firstPassMayHaveSpeech && !words.isEmpty &&
                (opening || end == duration) && length >= Time(seconds: 2)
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

    static let shortReplyMinimum = 0.7

    /// Keep a lone word from an adjacent chunk's overlap from masking a longer gap.
    static func possibleGaps(_ samples: [Float], sampleRate: Double, window: TimeRange,
                             shortReply: Bool = false) -> [TimeRange] {
        // Only a screened final reply may use less than a second of evidence.
        func detectedSpeech(_ block: [Float]) -> Bool {
            let presence = SpeechPresence.analyze(block, sampleRate: sampleRate)
            return presence.mayHaveSpeech || (shortReply && presence.speechLikeSeconds >= shortReplyMinimum)
        }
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
            guard detectedSpeech(Array(samples[span])) else { return nil }
            return range(span)
        }
        // A short utterance can straddle the split and fall under the one-second
        // speech threshold on both sides.
        if detected.isEmpty, spans.count > 1, detectedSpeech(samples) {
            return [range(samples.indices)]
        }
        // In a short final retry, the midpoint can fall just inside a
        // sentence. Keep a half-second of adjacent evidence for the first
        // or last saved word. Also keep the narrow window so an echo in
        // the margin alone cannot mark the stronger half as recovered.
        if spans.count == 2, detected.count == 1, samples.count < Int(sampleRate * 4) {
            let first = detected[0].start == window.start
            let margin = Int(sampleRate * 0.5)
            let adjacent = first ? half..<(half + margin) : (half - margin)..<half
            if SpeechPresence.analyze(Array(samples[adjacent]), sampleRate: sampleRate).speechLikeSeconds >= 0.2 {
                let expanded = first ? 0..<adjacent.upperBound : adjacent.lowerBound..<samples.count
                return [range(expanded), detected[0]]
            }
        }
        return detected
    }

    /// Wait until adjacent chunks and local retries are merged before judging
    /// which gaps remain. Preserve all of them for checking against saved words.
    static func unresolvedGaps(_ gaps: [TimeRange], after words: [TranscribedWord]) -> [TimeRange] {
        var cursor = 0
        return gaps.sorted { $0.start < $1.start }.filter { range in
            while cursor < words.count && words[cursor].end <= range.start { cursor += 1 }
            // Neither a sliver of the next utterance nor a very weak guess
            // is evidence that the missing phrase was recovered.
            var i = cursor
            while i < words.count, words[i].start < range.end {
                let word = words[i]
                if !weak(word), range.contains(word.start + word.duration.scaled(by: 0.5)) { return false }
                i += 1
            }
            return true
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
        let additions = additions(from: pieces, retaining: original, duration: duration)
        guard !additions.isEmpty else { return original }
        return (original + additions).sorted { $0.start < $1.start }
    }

    /// Only timed, distinct words may fill an otherwise missing interval.
    /// Join the confirmed answers first so even a later overlapping request
    /// takes priority over a draft from an empty final.
    static func reviewed(confirmed: [TranscribedWord],
                         provisional: [(chunk: TranscriptionChunk, words: [TranscribedWord])],
                         duration: Time) -> (words: [TranscribedWord], review: [TimeRange]) {
        guard !provisional.isEmpty else { return (confirmed, []) }
        let valid = provisional.map { chunk, words in
            (chunk, words.filter {
                $0.start >= .zero && $0.duration > .zero && $0.end <= chunk.range.duration
                    && !weak($0) && !token($0).isEmpty
            })
        }
        let extra = additions(from: valid, retaining: confirmed, duration: duration, trimEdges: false)
        guard !extra.isEmpty else { return (confirmed, []) }
        // A withdrawn sentence needs one short review stop, not one per
        // syllable. Never include a confirmed reply between two drafts.
        var review: [TimeRange] = []
        var next = 0
        for word in extra {
            if let last = review.last {
                while next < confirmed.count && confirmed[next].end <= last.end { next += 1 }
                if word.start - last.end <= Time(seconds: 0.35), word.end - last.start <= Time(seconds: 6),
                   next == confirmed.count || confirmed[next].start >= word.end {
                    review[review.count - 1] = TimeRange(start: last.start, end: max(last.end, word.end))
                    continue
                }
            }
            review.append(TimeRange(start: word.start, duration: word.duration))
        }
        return ((confirmed + extra).sorted { $0.start < $1.start }, review)
    }

    private static func additions(from pieces: [(chunk: TranscriptionChunk, words: [TranscribedWord])],
                                  retaining original: [TranscribedWord], duration: Time, trimEdges: Bool = true) -> [TranscribedWord] {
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
                guard trimEdges, word.end - limit <= jitter,
                      word.duration.scaled(by: 0.5) <= limit - word.start else { continue }
                word.duration = limit - word.start
            }
            additions.append(word)
        }
        return additions
    }

    private(set) var words: [TranscribedWord] = []

    mutating func receive(_ hypothesis: [TranscribedWord]) {
        guard let first = hypothesis.first else { return }
        // Keep completed words before a reset, even repeated syllables
        // within 250 ms. An untimed partial can still be the same word.
        let cutoff = first.start - Time(seconds: 0.25)
        words.removeAll { old in
            old.start >= first.start ||
            (old.duration == .zero && old.start >= cutoff && Self.token(old) == Self.token(first))
        }
        while var last = words.last, last.end > first.start {
            words.removeLast()
            // Adjacent words can disagree by a frame at the phrase edge.
            // Keep distinct, substantially disjoint words and trim only the
            // edge. A same-word revision still replaces the earlier result.
            let overlap = last.end - first.start
            if overlap <= Time(seconds: 0.04),
               overlap <= min(last.duration, first.duration).scaled(by: 0.25),
               Self.token(last) != Self.token(first) {
                last.duration = first.start - last.start
                words.append(last)
                break
            }
        }
        words.append(contentsOf: hypothesis)
    }

    private static func token(_ word: TranscribedWord) -> String {
        word.text.lowercased().trimmingCharacters(in: .punctuationCharacters)
    }

    /// Two chunks may segment the same phrase differently ("你", "好" versus
    /// "你好"). Require the same text and aligned endpoints. Do not remove
    /// accents or internal punctuation to force an apparent match.
    private static func splitCount(_ whole: TranscribedWord, parts: ArraySlice<TranscribedWord>) -> Int? {
        let tolerance = Time(seconds: 0.08)
        guard parts.count >= 2, let first = parts.first, whole.duration > first.duration,
              abs((first.start - whole.start).flicks) <= tolerance.flicks else { return nil }
        func normalized(_ text: String) -> String {
            text.lowercased().replacingOccurrences(of: "’", with: "'")
                .filter { !$0.isWhitespace }.trimmingCharacters(in: .punctuationCharacters)
        }
        let target = normalized(whole.text)
        guard !target.isEmpty else { return nil }
        var text = "", end = first.start
        for (index, part) in parts.prefix(8).enumerated() {
            guard abs((part.start - end).flicks) <= tolerance.flicks, part.end > end,
                  part.end <= whole.end + tolerance, !token(part).isEmpty else { break }
            text += part.text
            end = part.end
            if index > 0, whole.end - end <= tolerance, normalized(text) == target {
                return index + 1
            }
        }
        return nil
    }

    /// Apple reports zero for an unknown confidence. Keep normal ownership
    /// unless two tightly aligned alternatives have sharply different scores.
    private static func weak(_ word: TranscribedWord) -> Bool {
        word.confidence > 0 && word.confidence < 0.05
    }

    private static func preferNew(_ word: TranscribedWord, over old: TranscribedWord, owned: TimeRange) -> Bool {
        let overlap = min(word.end, old.end) - max(word.start, old.start)
        if overlap > .zero, overlap >= max(word.duration, old.duration).scaled(by: 0.8) {
            if weak(word), old.confidence >= 0.8 { return false }
            if weak(old), word.confidence >= 0.8 { return true }
        }
        return owned.contains(word.start + word.duration.scaled(by: 0.5))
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
            var consumed = Set<Int>(), remove = IndexSet()
            let incoming = local.map { value in
                var word = value
                word.start += chunk.range.start
                return word
            }
            var next = 0
            for (index, word) in incoming.enumerated() where index >= next {
                var match: Int?, closest = Int64.max
                for i in tail..<previous where !consumed.contains(i) {
                    let old = result[i]
                    let overlap = min(word.end, old.end) - max(word.start, old.start)
                    let shorter = min(word.duration, old.duration)
                    // Prefer the closest onset, even when the second half of
                    // a split word lasts longer. Disjoint repeats are real.
                    let distance = abs((old.start - word.start).flicks)
                    guard distance < closest else { continue }
                    let aligned = overlap > .zero || (shorter == .zero && distance == 0)
                    guard aligned, overlap > shorter.scaled(by: 0.5) ||
                        (distance <= jitter.flicks && token(old) == token(word)) else { continue }
                    match = i
                    closest = distance
                }
                guard let match else {
                    result.append(word)
                    continue
                }
                let old = result[match]
                consumed.insert(match)
                if let count = splitCount(word, parts: result[match..<previous]),
                   consumed.isDisjoint(with: (match + 1)..<(match + count)) {
                    let rest = (match + 1)..<(match + count)
                    consumed.formUnion(rest)
                    if chunk.owned.contains(word.start + word.duration.scaled(by: 0.5)) {
                        result[match] = word
                        remove.insert(integersIn: rest)
                    }
                } else if let count = splitCount(old, parts: incoming[index...]) {
                    next = index + count
                    if chunk.owned.contains(old.start + old.duration.scaled(by: 0.5)) {
                        result[match] = word
                        result.append(contentsOf: incoming[(index + 1)..<next])
                    }
                } else if preferNew(word, over: old, owned: chunk.owned) {
                    result[match] = word
                }
            }
            for i in remove.reversed() { result.remove(at: i) }
            if tail < previous { result[tail...].sort { $0.start < $1.start } }
        }
        return result
    }
}
