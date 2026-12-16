import EditorCore
import Foundation

/// Only the displayed, cleaned caption is reviewable. No raw recognition text
/// or source transcript is retained here, including when words were censored.
struct CaptionDraft: Identifiable, Equatable {
    let id: UUID
    let start: Time
    let text: String

    /// Both inputs are chronological. Never attach withdrawn words to an
    /// existing title on another layer, even if it has identical timing.
    static func lines(in track: Track, windows: [TimeRange]) -> [Self] {
        guard !windows.isEmpty, !track.hidden, !track.locked else { return [] }
        var index = 0
        var rows: [Self] = []
        for clip in track.clips where clip.isEnabled {
            while index < windows.count, windows[index].end <= clip.start { index += 1 }
            guard index < windows.count else { break }
            guard let title = clip.title, clip.graphic == nil,
                  clip.end > windows[index].start else { continue }
            rows.append(Self(id: clip.id, start: clip.start, text: title.text))
        }
        return rows
    }

    enum Issue: LocalizedError {
        case changed, empty, stars, speakers

        var errorDescription: String? {
            switch self {
            case .changed: "The caption changed. Check it on the timeline."
            case .empty: "Enter a caption."
            case .stars: "Keep the starred words in their original positions."
            case .speakers: "Keep the word count to preserve each speaker’s timing."
            }
        }
    }

    func corrected(_ input: String, in clip: Clip) throws -> TitleContent {
        guard clip.id == id, clip.start == start, var title = clip.title, title.text == text else { throw Issue.changed }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Issue.empty }
        guard trimmed != text else { return title }
        let tokens = TitleContent.wordRanges(in: trimmed).map { String(trimmed[$0]) }
        let old = TitleContent.wordRanges(in: text).map { String(text[$0]) }
        for i in old.indices where old[i].contains("*") {
            guard old.count == tokens.count, old[i] == tokens[i] else { throw Issue.stars }
        }
        if !title.words.isEmpty {
            if tokens.count == title.words.count {
                for i in tokens.indices where title.words[i].text != tokens[i] {
                    title.words[i].text = tokens[i]
                    title.words[i].emphasis = TitleContent.isEmphatic(tokens[i])
                }
            } else {
                let voices = Set(title.words.map(\.speaker))
                guard voices.count == 1 else { throw Issue.speakers }
                let range = TimeRange(start: clip.sourceStart, duration: clip.duration)
                title.words = Project.wordsByLength(trimmed, over: range, speaker: title.words.first?.speaker).map {
                    TitleWord(text: $0.text, start: $0.start, duration: $0.duration,
                              emphasis: TitleContent.isEmphatic($0.text), speaker: $0.speaker)
                }
            }
        }
        title.text = trimmed
        return title
    }
}

extension EditorModel {
    /// Keeping a line only acknowledges the local review. Editing makes
    /// one undo step and reattaches the remaining review at unchanged times.
    @MainActor
    func reviewCaption(_ row: CaptionDraft, text: String) throws {
        let progress = captionProgress
        guard !isGone, !isDragging, !progress.isRunning,
              progress.reviewDrafts.contains(row), let clip = project.clip(row.id) else { throw CaptionDraft.Issue.changed }
        let corrected = try row.corrected(text, in: clip)
        let remaining = progress.reviewDrafts.filter { $0.id != row.id }
        let gaps = progress.reviewGaps
        if corrected != clip.title {
            guard edit("Correct caption", { try $0.setTitle(row.id, corrected) }) else { throw CaptionDraft.Issue.changed }
        }
        progress.rememberGaps(gaps, drafts: remaining, in: self)
    }
}
