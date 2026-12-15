import Foundation

// Chapters from the timeline's markers: as YouTube's chapter lines for a video description ("00:00 Intro"), and as
// a chapter track in the exported file.

/// A chapter: where it starts (in the exported video's time) and its name.
public struct Chapter: Hashable, Sendable {
    public var start: Time
    public var title: String
    public init(start: Time, title: String) { self.start = start; self.title = title }
}

/// Why YouTube may not take the chapter lines as they are, in words for the user.
public enum ChapterWarning: Hashable, Sendable {
    /// No markers in the part exported.
    case noMarkers
    /// The first marker wasn't at the start: an "Intro" line at 00:00 was added (YouTube needs one there).
    case addedStart
    /// YouTube needs at least three chapters.
    case tooFew(count: Int)
    /// Two chapters start less than ten seconds apart (YouTube needs at least ten seconds each); their lines.
    case tooShort(title: String, seconds: Double)

    public var message: String {
        switch self {
        case .noMarkers:
            return "There are no markers to make chapters from. Add a marker where each chapter starts."
        case .addedStart:
            return "YouTube needs the first chapter at 00:00, so an \"Intro\" chapter was added there."
        case .tooFew(let count):
            return "YouTube needs at least 3 chapters; there \(count == 1 ? "is 1" : "are \(count)")."
        case .tooShort(let title, let seconds):
            return "The chapter \"\(title)\" is only \(Int(seconds)) seconds long; YouTube needs at least 10 seconds each."
        }
    }
}

extension Project {
    /// The markers in the range as chapters, in order, timed from the range's start. Unnamed markers are called
    /// "Chapter 1", "Chapter 2"…; line breaks in names become spaces. Two markers at the same time make one chapter.
    public func chapters(range: ExportRange = .whole) -> [Chapter] {
        guard let window = range.resolve(in: self) else { return [] }
        var out: [Chapter] = []
        let inside = markers.filter { $0.time >= window.start && $0.time < window.end }.sorted { $0.time < $1.time }
        for marker in inside {
            let start = marker.time - window.start
            if out.last?.start == start { continue }
            let name = marker.name.split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
            out.append(Chapter(start: start, title: name.isEmpty ? "Chapter \(out.count + 1)" : name))
        }
        return out
    }

    /// YouTube's chapter lines for a video description, and what YouTube would object to. The first line is
    /// always at 00:00 (an "Intro" is added when no marker is in the first second). Times are whole seconds,
    /// "M:SS"-style with two-digit minutes ("01:05"), or "H:MM:SS" when the video is an hour or longer.
    public func youTubeChapters(range: ExportRange = .whole) -> (text: String, warnings: [ChapterWarning]) {
        var chapters = self.chapters(range: range)
        let length = range.resolve(in: self)?.duration ?? .zero
        guard !chapters.isEmpty else { return ("", [.noMarkers]) }
        var warnings: [ChapterWarning] = []
        // Whole seconds, as YouTube reads them; a marker in the first second counts as the start.
        var seconds = chapters.map { Int64($0.start.flicks / Time.perSecond) }
        if seconds[0] > 0 {
            chapters.insert(Chapter(start: .zero, title: "Intro"), at: 0)
            seconds.insert(0, at: 0)
            warnings.append(.addedStart)
        } else {
            chapters[0].start = .zero
        }
        if chapters.count < 3 { warnings.append(.tooFew(count: chapters.count)) }
        let total = Int64(length.flicks / Time.perSecond)
        for i in chapters.indices {
            let end = i + 1 < chapters.count ? seconds[i + 1] : total
            let long = end - seconds[i]
            if long < 10 { warnings.append(.tooShort(title: chapters[i].title, seconds: Double(max(0, long)))) }
        }
        let hours = total >= 3600
        let lines = chapters.indices.map { i in
            YouTubeChapterFormat.timestamp(seconds[i], hours: hours) + " " + chapters[i].title
        }
        return (lines.joined(separator: "\n"), warnings)
    }

    /// The chapters as the samples of a chapter track over the window (timeline time): each chapter lasts until
    /// the next; before the first marker an "Intro" (a chapter track must start at the beginning).
    public func chapterSamples(window: TimeRange) -> [TimedText.Sample] {
        let list = chapters(range: .range(window))
        guard !list.isEmpty else { return [] }
        var cues: [(text: String, range: TimeRange)] = []
        if list[0].start > .zero { cues.append((text: "Intro", range: TimeRange(start: window.start, end: window.start + list[0].start))) }
        for (i, chapter) in list.enumerated() {
            let start = window.start + chapter.start
            let end = i + 1 < list.count ? window.start + list[i + 1].start : window.end
            cues.append((text: chapter.title, range: TimeRange(start: start, end: end)))
        }
        return TimedText.samples(cues, window: window)
    }
}

enum YouTubeChapterFormat {
    static func timestamp(_ seconds: Int64, hours: Bool) -> String {
        let s = max(0, seconds)
        if hours { return String(format: "%lld:%02lld:%02lld", s / 3600, s / 60 % 60, s % 60) }
        return String(format: "%02lld:%02lld", s / 60, s % 60)
    }
}
