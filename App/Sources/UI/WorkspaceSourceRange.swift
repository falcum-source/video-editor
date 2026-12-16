import EditorCore
import Foundation

/// A source draft belongs to one recording and one destination timeline. Track
/// changes are handled separately so an unavailable target never auto-reroutes.
struct WorkspaceSourceRange {
    let item: UUID
    let media: UUID
    let path: [UUID]
    let asset: ObjectIdentifier
    let rate: FrameRate
    let frames: ClosedRange<Int64>
    private let file: String
    private let duration: EditorCore.Time
    private let audio: [MediaAudioStream]?
    private let bounds: TimeRange
    private let marks: SourceMarks?
    private(set) var first: Int64
    private(set) var last: Int64
    private(set) var cursor: Int64
    var targets: SourceEditTargets

    init?(item: UUID, project: Project, path: [UUID], asset: ObjectIdentifier, targets: SourceEditTargets) {
        let id = project.panel.subclip(item)?.mediaID ?? item
        guard let source = project.mediaItem(id), source.kind == .video || source.kind == .audio,
              let bounds = project.sourceRange(ofItem: item),
              let selected = item == id ? project.sourceRange(of: id) : bounds else { return nil }
        let rate = project.settings.frameRate
        let low = rate.frameIndex(at: rate.ceil(bounds.start))
        let high = rate.frameIndex(at: rate.floor(bounds.end)) - 1
        let start = rate.frameIndex(at: rate.ceil(selected.start))
        let finish = rate.frameIndex(at: rate.floor(selected.end)) - 1
        guard low <= start, start <= finish, finish <= high else { return nil }
        self.item = item
        media = id
        self.asset = asset
        self.path = path
        self.targets = targets
        self.bounds = bounds
        self.rate = rate
        file = source.fileName
        duration = source.duration
        audio = source.audioStreams
        marks = item == id ? project.sourceMarks(of: id) : nil
        frames = low...high
        first = start
        last = finish
        cursor = start
    }

    var span: TimeRange { TimeRange(start: rate.time(ofFrame: first), end: rate.time(ofFrame: last + 1)) }
    var saved: Bool { marks?.inPoint == span.start && marks?.outPoint == span.end }
    var canClear: Bool { marks != nil }

    func matches(_ project: Project, path: [UUID], asset: ObjectIdentifier) -> Bool {
        guard self.path == path, self.asset == asset, project.settings.frameRate == rate,
              let source = project.mediaItem(media), source.fileName == file, source.duration == duration,
              source.audioStreams == audio, project.sourceRange(ofItem: item) == bounds else { return false }
        if item != media { return project.panel.subclip(item)?.mediaID == media }
        return project.sourceMarks(of: media) == marks
    }

    /// A successful first video edit may adopt the recording's frame rate.
    /// Preserve the current source times only across that synchronous change.
    func afterMatchingFirstVideo(in project: Project) -> Self? {
        guard path.isEmpty, rate != project.settings.frameRate,
              let source = project.mediaItem(media), source.kind == .video,
              source.fileName == file, source.duration == duration, source.audioStreams == audio,
              var next = Self(item: item, project: project, path: path, asset: asset, targets: targets),
              next.media == media else { return nil }
        func index(_ time: EditorCore.Time) -> Int64 {
            next.rate.frameIndex(at: next.rate.snap(time))
        }
        next.seek(index(span.start))
        next.markIn()
        next.seek(max(next.first, index(span.end) - 1))
        next.markOut()
        next.seek(index(rate.time(ofFrame: cursor)))
        return next
    }

    mutating func seek(_ index: Int64) { cursor = max(frames.lowerBound, min(frames.upperBound, index)) }
    mutating func markIn() { first = cursor; last = max(last, first) }
    // The picture at Out is included. Only the engine receives the exclusive boundary.
    mutating func markOut() { last = cursor; first = min(first, last) }
}
