import EditorCore
import Foundation

/// A snapshot of the exact words and rules shown before replacing clips.
struct CaptionTimingPreview: Sendable {
    struct Request: Equatable, Sendable {
        let project: Project
        let trackID: UUID
        let style: CaptionStyle
    }

    let request: Request
    let lines: [TimedCaption]
    let estimated: Int
    let issue: String?

    init(_ request: Request) {
        self.request = request
        let result = Self.inspect(request)
        lines = result.lines
        estimated = result.estimated
        issue = result.issue
    }

    private static func inspect(_ request: Request) -> (lines: [TimedCaption], estimated: Int, issue: String?) {
        let project = request.project
        guard let track = project.track(request.trackID), !track.locked else {
            return ([], 0, "Choose an unlocked captions track.")
        }
        var estimated = 0
        for clip in track.clips {
            guard let title = clip.title, project.mediaItem(clip.mediaID)?.kind == .title,
                  clip.graphic == nil else {
                return ([], 0, "Move captions to a track of their own first. Regrouping could overwrite other clips here.")
            }
            guard clip.isEnabled, clip.name == nil, clip.label == nil,
                  clip.linkID == nil, clip.groupID == nil, clip.keyframes.isEmpty,
                  clip.effects.isEmpty, clip.masks.isEmpty, clip.transitionIn == nil,
                  clip.fadeIn == .zero, clip.fadeOut == .zero, clip.color.isIdentity,
                  clip.opacity == 1, clip.blendMode == .normal, clip.speed == 1, !clip.isRemapped else {
                return ([], 0, "This track has linked, grouped or individually edited clips. Regrouping would discard those edits.")
            }
            let count = TitleContent.wordRanges(in: title.text).count
            guard count > 0 else { return ([], 0, "A blank caption would be removed. Edit it first.") }
            if title.words.count != count {
                if Set(title.words.compactMap(\.speaker)).count > 1 {
                    return ([], 0, "Fix the speaker for the edited caption before regrouping. Its words no longer match the timing.")
                }
                estimated += 1
            }
        }
        guard let words = try? project.captionTrackWords(trackID: request.trackID), !words.isEmpty else {
            return ([], 0, "No caption words to regroup.")
        }
        let raw = Project.timedCaptionLines(words.map(\.word), style: request.style, frameRate: project.settings.frameRate)
        let lines = CaptionTimelineBounds.fit(raw, in: project)
        let before = words.map { $0.word.text }
        let after = lines.flatMap { line in TitleContent.wordRanges(in: line.text).map { String(line.text[$0]) } }
        guard before == after else {
            return ([], 0, "Some words would change. Check the text and word timing before trying again.")
        }
        return (lines, estimated, nil)
    }

    /// Core's unbounded regrouping can place a final title after the last
    /// picture. Build the reviewed lines with Core's normal title/word mapping
    /// and move only their clips back to the original, already checked track.
    func apply(to project: inout Project, keepLooks: Bool) throws {
        let id = request.trackID
        guard project == request.project, issue == nil, !lines.isEmpty,
              let old = project.track(id), old.kind == .video else { throw CaptionError.nothingToCaption }
        var owners: [Time: UUID] = [:]
        if keepLooks {
            for entry in try project.captionTrackWords(trackID: id) where owners[entry.word.start] == nil {
                owners[entry.word.start] = entry.clipID
            }
        }
        let originals = Dictionary(uniqueKeysWithValues: old.clips.map { ($0.id, $0) })
        var updated = project
        let made = try updated.addCaptions(timed: lines, style: request.style)
        guard let temporary = updated.tracks.firstIndex(where: { $0.id == made }) else { throw CaptionError.nothingToCaption }
        var clips = updated.tracks.remove(at: temporary).clips
        guard clips.count == lines.count, let track = updated.tracks.firstIndex(where: { $0.id == id }) else {
            throw CaptionError.nothingToCaption
        }
        for i in clips.indices where keepLooks {
            guard let time = lines[i].words.first?.start, let owner = owners[time],
                  let source = originals[owner], let look = source.title, let title = clips[i].title else {
                throw CaptionError.nothingToCaption
            }
            clips[i].title = title.withLook(of: look)
            clips[i].transform = source.transform
        }
        updated.tracks[track].clips = clips
        CaptionTimelineBounds.ensureVisible(trackID: id, in: &updated)
        project = updated
    }
}
