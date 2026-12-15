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
            guard clip.linkID == nil, clip.groupID == nil, clip.keyframes.isEmpty,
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
        let lines = Project.timedCaptionLines(words.map(\.word), style: request.style, frameRate: project.settings.frameRate)
        let before = words.map { $0.word.text }
        let after = lines.flatMap { line in TitleContent.wordRanges(in: line.text).map { String(line.text[$0]) } }
        guard before == after else {
            return ([], 0, "Some words would change. Check the text and word timing before trying again.")
        }
        return (lines, estimated, nil)
    }
}
