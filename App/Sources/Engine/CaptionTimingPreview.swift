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
        let raw = GameDialogue.lines(words.map(\.word), style: request.style,
                                     frameRate: project.settings.frameRate, settings: project.settings)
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
    func apply(to root: inout Project, keepLooks: Bool) throws {
        let id = request.trackID
        var updated = request.project
        let focus = updated.focusedSequence
        let current = focus.flatMap { root.focused(on: $0) } ?? root
        guard root.focusedSequence == nil, current == updated,
              issue == nil, !lines.isEmpty, let old = updated.track(id), old.kind == .video else {
            throw CaptionError.nothingToCaption
        }
        let made = try updated.addCaptions(timed: lines, style: request.style)
        guard let temporary = updated.tracks.firstIndex(where: { $0.id == made }) else { throw CaptionError.nothingToCaption }
        var clips = updated.tracks.remove(at: temporary).clips
        guard clips.count == lines.count, let track = updated.tracks.firstIndex(where: { $0.id == id }) else {
            throw CaptionError.nothingToCaption
        }
        if keepLooks {
            // Trimming can clamp two adjacent words to the same time. The
            // reviewed word order still identifies both clips unambiguously.
            let words = try updated.captionTrackWords(trackID: id)
            let originals = Dictionary(uniqueKeysWithValues: old.clips.map { ($0.id, $0) })
            var next = 0
            for i in clips.indices {
                guard next < words.count, let source = originals[words[next].clipID],
                      let look = source.title, let title = clips[i].title else { throw CaptionError.nothingToCaption }
                clips[i].title = title.withLook(of: look)
                clips[i].transform = source.transform
                next += TitleContent.wordRanges(in: lines[i].text).count
            }
        }
        updated.tracks[track].clips = clips
        if !keepLooks { GameDialogue.finish(in: &updated, trackID: id, style: request.style) }
        CaptionTimelineBounds.ensureVisible(trackID: id, in: &updated)
        if focus == nil { root = updated } else { root.absorb(updated) }
        Self.removeReplacedTitles(old.clips, from: &root)
    }

    /// Only discard untouched media created by insertTitle for the replaced
    /// clips. Check references after absorb so Main and every sequence count.
    private static func removeReplacedTitles(_ clips: [Clip], from root: inout Project) {
        var keep = root.mediaUsedAnywhere
        keep.formUnion(root.panel.entries.map(\.id))
        keep.formUnion(root.panel.subclips.map(\.mediaID))
        keep.formUnion(root.sourceMarks.map(\.mediaID))
        var generated: [UUID: MediaItem] = [:]
        for clip in clips where !keep.contains(clip.mediaID) {
            guard let first = clip.title?.text.split(whereSeparator: \.isNewline).first else { continue }
            generated[clip.mediaID] = MediaItem(id: clip.mediaID, name: String(first.prefix(40)), kind: .title,
                                                fileName: "", duration: .zero)
        }
        root.media.removeAll { generated[$0.id] == $0 }
    }
}
