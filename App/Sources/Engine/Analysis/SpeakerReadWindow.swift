import EditorCore
import Foundation

/// A few nearby, measurable words in the original file. The decoder needn't read the silence after them.
struct SpeakerReadWindow {
    var range: TimeRange
    var indices: [Int]

    static func plan(words: [TranscriptWord], indices: [Int], length: Time) -> [Self] {
        let limit = Time(seconds: 12)
        var windows: [Self] = []
        for i in indices {
            let word = words[i]
            // SpeakerReading.measure requires at least 5,760 samples at 48 kHz.
            guard word.duration >= Time(seconds: 0.12), word.duration <= limit,
                  word.start >= .zero, word.end <= length, word.speakerCleared != true,
                  word.confidence == 0 || word.confidence >= 0.45,
                  i == 0 || words[i - 1].end <= word.start,
                  i + 1 == words.count || words[i + 1].start >= word.end else { continue }
            if let last = windows.indices.last, word.end - windows[last].range.start <= limit,
               word.start - windows[last].range.end <= Time(seconds: 1) {
                windows[last].range.duration = word.end - windows[last].range.start
                windows[last].indices.append(i)
            } else {
                windows.append(Self(range: word.range, indices: [i]))
            }
        }
        return windows
    }

    /// Keep a late start or missing buffer from shifting another voice onto an earlier word.
    @discardableResult
    static func place(_ samples: [Float], at offset: Int, into pcm: inout [Float]) -> Range<Int> {
        guard offset < pcm.count, offset > -samples.count else { return 0..<0 }
        let start = max(0, offset), skip = max(0, -offset)
        let count = min(pcm.count - start, samples.count - skip)
        let placed = start..<(start + count)
        pcm.replaceSubrange(placed, with: samples[skip..<(skip + count)])
        return placed
    }
}
