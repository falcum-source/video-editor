import EditorCore
import Foundation

/// A few nearby, measurable words in the original file. The decoder needn't read the silence after them.
struct SpeakerReadWindow {
    var range: TimeRange
    var indices: [Int]

    static func plan(words: [TranscriptWord], indices: [Int], length: Time) -> [Self] {
        let limit = Time(seconds: 12)
        var windows: [Self] = []
        // Transcript starts and selected indices are sorted, but ends need
        // not be. A long utterance can cover several shorter replies even
        // when the edit excludes that utterance or it has low confidence.
        var cursor = 0
        var previousEnd = Time.zero
        for i in indices {
            while cursor < i {
                previousEnd = max(previousEnd, words[cursor].end)
                cursor += 1
            }
            let word = words[i]
            // SpeakerReading.measure requires at least 5,760 samples at 48 kHz.
            guard word.duration >= Time(seconds: 0.12), word.duration <= limit,
                  word.start >= .zero, word.end <= length, word.speakerCleared != true,
                  word.confidence == 0 || word.confidence >= 0.45,
                  previousEnd <= word.start,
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

    /// The fixed-size reader rounds capacity up in floating point. For
    /// example 1.1 s can allocate 52,801 slots for 52,800 actual frames.
    static func exactFrames(duration: Time, capacity: Int) -> Int? {
        let step = Time.perSecond / 48_000
        guard duration.flicks > 0, duration.flicks.isMultiple(of: step),
              let frames = Int(exactly: duration.flicks / step),
              capacity == frames || capacity == frames + 1 else { return nil }
        return frames
    }

    /// Quantised timestamps may land a fraction of a sample off grid.
    /// Half a sample is ambiguous. A whole sample is a real gap or overlap.
    static func packetStarts(at offset: Time, frame: Int, rate: Int) -> Bool {
        guard (8_000...48_000).contains(rate), (0...rate / 4).contains(frame),
              offset.flicks >= 0, offset.flicks <= Time.perSecond / 4 else { return false }
        let error = offset.flicks * Int64(rate) - Int64(frame) * Time.perSecond
        return abs(error) < Time.perSecond / 2
    }

    /// A converter can withhold its last output frames. Retry only a short
    /// suffix at native rate. Never infer silence from the preallocated zeros.
    static func missingTail(frames: Int, decoded: IndexSet) -> Range<Int>? {
        guard frames > 0, let last = decoded.last, last < frames - 1,
              frames - last - 1 <= 12_000 else { return nil }
        return (last + 1)..<frames
    }

    /// Samples cover [timestamp, timestamp + one native sample). Supply only
    /// the missing end of the 48 kHz window. Require continuous native samples
    /// through its last instant, even on the *other* microphone.
    static func recoverTail(_ native: [Float], rate: Int, into pcm: inout [Float],
                            decoded: inout IndexSet, frames: Int? = nil) {
        let count = frames ?? pcm.count
        guard count <= pcm.count, let missing = missingTail(frames: count, decoded: decoded),
              (8_000...48_000).contains(rate), native.count <= rate / 4,
              native.count * 48_000 == min(count, 12_000) * rate,
              native.allSatisfy(\.isFinite) else { return }
        let start = max(0, count - 12_000)
        for frame in missing {
            let position = (frame - start) * rate
            let i = position / 48_000
            let fraction = Float(position % 48_000) / 48_000
            let next = native[min(i + 1, native.count - 1)]
            pcm[frame] = native[i] * (1 - fraction) + next * fraction
        }
        decoded.insert(integersIn: missing)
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
