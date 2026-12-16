import EditorCore

/// A template's clock is independent from the timeline. A new play starts
/// at the entrance. A paused or scrubbed preview resumes at the chosen frame.
struct TemplatePlayback: Equatable {
    /// A two-frame 60 fps loop otherwise lands on frame zero at every 15 Hz
    /// refresh. Reserve six refresh intervals without retiming any artwork.
    struct Timing {
        static let tickNanoseconds: UInt64 = 66_666_667
        let seconds: Double
        let adjustedSpeed: Double?

        init(duration: EditorCore.Time, speed: Double) {
            let requested = duration.seconds / speed
            seconds = max(0.4, requested)
            adjustedSpeed = requested < seconds ? duration.seconds / seconds : nil
        }
    }

    private enum Phase { case poster, playing, paused }
    private var phase = Phase.poster
    private(set) var progress = 0.5
    var playing: Bool { phase == .playing }

    mutating func toggle() {
        if playing {
            phase = .paused
        } else {
            if phase == .poster || progress >= 1 { progress = 0 }
            phase = .playing
        }
    }

    mutating func scrub(_ value: Double) {
        guard value.isFinite else { return }
        progress = min(1, max(0, value))
        phase = .paused
    }

    mutating func advance(from start: Double, elapsed: Double, length: Double, loop: Bool = false) {
        guard playing, length > 0, elapsed.isFinite, elapsed >= 0 else { return }
        let next = start + elapsed / length
        guard next.isFinite else { return }
        if loop {
            progress = next.truncatingRemainder(dividingBy: 1)
        } else if next >= 1 {
            self = TemplatePlayback()
        } else {
            progress = next
        }
    }

    mutating func step(_ count: Int, duration: EditorCore.Time, rate: FrameRate) {
        guard duration >= rate.frame else { return }
        let last = duration - rate.frame
        let now = min(last, rate.floor(duration.scaled(by: progress)))
        let next = (now + rate.frame.scaled(by: Double(count))).clamped(.zero, last)
        scrub(Double(next.flicks) / Double(duration.flicks))
    }

    static func duration(_ chosen: EditorCore.Time?, rate: FrameRate, at playhead: EditorCore.Time,
                         end: EditorCore.Time) -> EditorCore.Time {
        let start = max(.zero, rate.snap(playhead))
        // An explicit “to end” choice must not extend a short edit with black.
        // On an empty sequence (or at its end) use the ordinary still length.
        let length = chosen ?? (end > start ? end - start : Project.stillDuration)
        return max(rate.frame, rate.floor(length))
    }
}
