import Foundation
import EditorCore

/// Both recognition and saved transcripts use the same frame-aligned caption lines.
/// The minimum reading time and rounding of late words must not lengthen the edit.
enum CaptionTimelineBounds {
    /// A word heard just before a trim can snap to the next take. Fit those
    /// lines to the outgoing frame too. Ordinary cuts through continuous speech
    /// stay inside the same passage, and a line spanning a cut stays together.
    static func fit(_ lines: [TimedCaption], in project: Project) -> [TimedCaption] {
        let rate = project.settings.frameRate
        let end = rate.floor(project.duration)
        let cuts = Set(CaptionTranscript.passages(in: project).map { $0.last.end }.filter { $0 < end })
        guard !cuts.isEmpty else { return fit(lines, duration: end, rate: rate) }
        var result: [TimedCaption] = []
        var first = 0
        for i in lines.indices {
            guard let last = lines[i].words.last else { continue }
            let cut = rate.ceil(last.end)
            guard cuts.contains(cut), last.start < cut, lines[i].range.start >= cut - rate.frame,
                  lines[i].range.end > cut,
                  i + 1 == lines.endIndex || (lines[i + 1].words.first?.start ?? .zero) >= cut else { continue }
            result += fit(Array(lines[first...i]), duration: cut, rate: rate)
            first = i + 1
        }
        result += fit(Array(lines[first...]), duration: end, rate: rate)
        return result
    }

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

    @discardableResult
    static func add(_ captions: [TimedCaption], style: CaptionStyle, to project: inout Project) throws -> UUID {
        let id = try project.addCaptions(timed: captions, style: style)
        GameDialogue.finish(in: &project, trackID: id, style: style)
        ensureVisible(trackID: id, in: &project)
        return id
    }

    /// The first frame of a fade is transparent. Restyling can bring a fade
    /// back after fitting, including on an internal trim or repeat.
    static func ensureVisible(trackID: UUID, in project: inout Project) {
        guard let track = project.tracks.firstIndex(where: { $0.id == trackID }) else { return }
        let frame = project.settings.frameRate.frame
        for index in project.tracks[track].clips.indices {
            let clip = project.tracks[track].clips[index]
            guard let title = clip.title, !GameDialogue.matches(title) else { continue }
            let entrance = title.animation.inStyle
            let revealsWords = entrance == .typewriter || entrance == .wordPop || entrance == .wordSnap || entrance == .punch
            if clip.duration <= frame || (revealsWords && title.words.last.map({ $0.start - clip.sourceStart >= clip.duration - frame }) == true) {
                project.tracks[track].clips[index].title?.animation.inStyle = .none
            }
        }
    }
}
