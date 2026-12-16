import EditorCore
import Foundation

/// Preparing thousands of timed titles must not occupy the main actor.
/// A result is private until the owner rechecks the sequence and source words.
struct CaptionGeneration: Sendable {
    struct Result: Sendable {
        var project: Project
        let undoName: String
        let recordings: Set<UUID>
        var newTrackID: UUID?
    }

    struct Issue: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    let project: Project
    let path: [UUID]
    let style: CaptionStyle
    let previous: [Track]
    let files: [UUID: Transcript]?
    var nestedRoutes: [UUID: [Int]]? = nil

    func isCurrent(in current: Project, path currentPath: [UUID], transcripts: [UUID: Transcript]) -> Bool {
        path == currentPath && current == project && (files == nil || files == transcripts)
    }

    func prepare(heard: [TranscribedWord] = [], allowPartial: Bool = false) throws -> Result {
        try Task.checkCancellation()
        var style = style
        var words = heard
        var recordings = Set<UUID>()
        var timing = project
        if let files {
            if let nestedRoutes {
                timing = try NestedCaptionInput.timeline(project, files: files, routes: nestedRoutes)
            }
            if (!allowPartial || nestedRoutes != nil), let warning = CaptionGenerationReview.warning(in: timing, transcripts: files) {
                throw Issue(reason: warning + " Open Auto captions and choose Timeline audio to listen again.")
            }
            let spoken = CaptionTranscript.words(timing, files: files)
            recordings = Set(spoken.map(\.mediaID))
            words = Project.captionWords(spoken)
            if nestedRoutes != nil && words.isEmpty { throw NestedCaptionInput.Issue.silent }
            if words.isEmpty && !project.untranscribedMedia(files).isEmpty {
                throw Issue(reason: "Transcribe the timeline first (Text panel), then make captions from it.")
            }
            if style.cleanup.language.isEmpty, let first = spoken.first, let locale = files[first.mediaID]?.locale {
                style.cleanup.language = locale
            }
        }
        try Task.checkCancellation()
        let lines = GameDialogue.lines(words, style: style, frameRate: project.settings.frameRate,
                                       settings: project.settings)
        guard !lines.isEmpty else { throw Issue(reason: "No speech was found on the timeline.") }
        try Task.checkCancellation()
        let captions = CaptionTimelineBounds.fit(lines, in: timing)
        guard !captions.isEmpty else { throw Issue(reason: "No captions fit in the current edit.") }
        let match = CaptionGenerationReview.duplicate(captions, in: project, fromTranscript: files != nil)
        if let match, !(previous.contains(match) && previous.count > 1) {
            throw Issue(reason: "These captions already exist on “\(match.name)”" + (match.hidden ? " (hidden)." : ".")
                + " Choose the track to change its style or timing. No track was added.")
        }
        try Task.checkCancellation()
        var next = project
        for old in previous where old.id != match?.id {
            guard let index = next.tracks.firstIndex(where: { $0.id == old.id }), next.tracks[index] == old,
                  CaptionGenerationReview.canHide(old) else {
                throw Issue(reason: "An earlier caption track changed. Review the tracks and try again.")
            }
            next.tracks[index].hidden = true
        }
        var newTrackID: UUID?
        if match == nil {
            do { newTrackID = try CaptionTimelineBounds.add(captions, style: style, to: &next) }
            catch { throw Issue(reason: "Couldn't put the captions on the timeline. Check the existing tracks and try again.") }
        }
        try Task.checkCancellation()
        return Result(project: next, undoName: match == nil ? "Add captions" : "Show matching captions",
                      recordings: recordings, newTrackID: newTrackID)
    }
}
