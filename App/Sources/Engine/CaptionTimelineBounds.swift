import EditorCore

/// Both recognition and saved transcripts use the same frame-aligned caption lines.
/// The minimum reading time and rounding of late words must not lengthen the edit.
enum CaptionTimelineBounds {
    static func fit(_ lines: [TimedCaption], duration: Time, rate: FrameRate) -> [TimedCaption] {
        let end = rate.floor(duration)
        guard end >= rate.frame, let last = lines.last else { return [] }
        guard last.range.end > end else { return lines }
        let finalFrame = end - rate.frame
        var result = lines
        // Several words may snap to the edit end. Keep their order, including speaker IDs,
        // in one title instead of placing successive one-frame titles past the cut.
        var index = result.count - 1
        while index > 0 && result[index - 1].range.start >= finalFrame { index -= 1 }
        var tail = result[index]
        if index + 1 < result.count {
            let suffix = result[index...]
            tail.text = suffix.map(\.text).joined(separator: " ")
            tail.words = suffix.flatMap(\.words)
            result.removeSubrange((index + 1)...)
        }
        let start = min(tail.range.start, finalFrame)
        if index > 0 && result[index - 1].range.end > start {
            result[index - 1].range = TimeRange(start: result[index - 1].range.start, end: start)
        }
        tail.range = TimeRange(start: start, end: end)
        result[index] = tail
        return result
    }

    /// The first frame of a fade is transparent. A one-frame title or a word revealed
    /// on the last frame never gets a second frame to become visible.
    static func add(_ captions: [TimedCaption], style: CaptionStyle, to project: inout Project) throws {
        let id = try project.addCaptions(timed: captions, style: style)
        guard let track = project.tracks.firstIndex(where: { $0.id == id }) else { return }
        let frame = project.settings.frameRate.frame
        // Fitting the tail can shorten the last title and its immediate predecessor.
        for index in project.tracks[track].clips.indices.suffix(2) {
            let clip = project.tracks[track].clips[index]
            guard let title = clip.title else { continue }
            let entrance = title.animation.inStyle
            let revealsWords = entrance == .typewriter || entrance == .wordPop || entrance == .punch
            if clip.duration <= frame || (revealsWords && title.words.last.map({ $0.start >= clip.duration - frame }) == true) {
                project.tracks[track].clips[index].title?.animation.inStyle = .none
            }
        }
    }
}
