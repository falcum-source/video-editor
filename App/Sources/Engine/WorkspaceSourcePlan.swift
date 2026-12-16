import EditorCore
import Foundation

/// A single pass from the source playhead through the displayed Out frame.
/// The player contains just this part of the recording, with a local zero.
struct WorkspaceSourcePlan {
    let range: TimeRange
    let rate: FrameRate
    let stream: Int?
    let trackID: Int?

    enum Failure: LocalizedError {
        case changed, audio, censored, unavailable

        var errorDescription: String? {
            switch self {
            case .changed: "Recording changed. Choose the source again."
            case .audio: "Choose an available audio track for this range."
            case .censored: "Source audio is off for censored recordings. Listen in Program."
            case .unavailable: "Couldn’t play this source range."
            }
        }
    }

    init(media: MediaItem, rate: FrameRate, marks: TimeRange, cursor: Int64,
         stream: Int?, trackIDs: [Int], censored: Bool) throws {
        guard media.kind == .video || media.kind == .audio, marks.start >= .zero, marks.end <= media.duration,
              marks.duration >= rate.frame, rate.floor(marks.start) == marks.start, rate.floor(marks.end) == marks.end
        else { throw Failure.unavailable }
        if let stream {
            guard !censored else { throw Failure.censored }
            guard media.audioStreamCount == trackIDs.count, trackIDs.indices.contains(stream),
                  trackIDs[stream] != 0, Set(trackIDs).count == trackIDs.count else { throw Failure.changed }
            // Legacy single-track recordings are unambiguous. Never guess
            // which microphone to use if multiple track IDs aren't known.
            if let expected = media.audioStream(stream)?.trackID, expected != 0 {
                guard trackIDs[stream] == expected else { throw Failure.changed }
            } else if trackIDs.count != 1 {
                throw Failure.changed
            }
        } else if media.kind == .audio { throw Failure.audio }
        let first = rate.frameIndex(at: marks.start)
        let last = rate.frameIndex(at: marks.end) - 1
        let start = first <= cursor && cursor < last ? rate.time(ofFrame: cursor) : marks.start
        self.range = TimeRange(start: start, end: marks.end)
        self.rate = rate
        self.stream = stream
        trackID = stream.map { trackIDs[$0] }
    }

    func frame(elapsed: EditorCore.Time) -> Int64 {
        let at = elapsed.clamped(.zero, range.duration)
        return min(rate.frameIndex(at: range.end) - 1, rate.frameIndex(at: range.start + at))
    }
}
