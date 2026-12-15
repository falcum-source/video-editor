import EditorCore
import Foundation

// Automatic captions: the timeline's speech, heard by Apple's speech recogniser, as title clips on a new
// "Captions" video track on top. Screens observe `model.captionProgress` (`fraction` 0…1, `isRunning`) for a bar.
extension EditorModel {
    /// Listens to the whole timeline's sound and puts what is said on it as captions, one undo step ("Add
    /// captions"). Asks for speech recognition the first time. False, with `message` saying why, when no captions
    /// were added (also when cancelled, then without a message). The captions are timed to the timeline as it was
    /// when this started.
    @MainActor
    func generateCaptions(locale: Locale = .current, style: CaptionStyle = CaptionStyle()) async -> Bool {
        let progress = captionProgress
        guard progress.begin() else { return false }
        defer { progress.end() }
        guard await TimelineTranscriber.requestPermission() else {
            message = TimelineTranscriber.Failure.notAllowed.errorDescription
            return false
        }
        // The media must be open, or the timeline would be silent.
        await open()
        guard !progress.isCancelled else { return false }
        guard let built = CompositionBuilder.build(project, library: library, filler: nil) else {
            message = TimelineTranscriber.Failure.noSound.errorDescription
            return false
        }
        let rate = project.settings.frameRate
        let report = progress.reporter()
        let job = Task { try await TimelineTranscriber.transcribe(built, locale: locale, progress: report) }
        progress.attach(job)

        let words: [TranscribedWord]
        do {
            words = try await job.value
        } catch is CancellationError {
            return false
        } catch {
            if !progress.isCancelled {
                message = (error as? LocalizedError)?.errorDescription ?? TimelineTranscriber.Failure.recognitionFailed.errorDescription
            }
            return false
        }
        guard !progress.isCancelled else { return false }
        // With the heard words' timing, so word-by-word styles follow the speech.
        let captions = Project.timedCaptionLines(words, style: style, frameRate: rate)
        guard !captions.isEmpty else {
            message = "No speech was found on the timeline."
            return false
        }
        // A drag takes every change into its own undo step: this waits for its end.
        while isDragging { try? await Task.sleep(nanoseconds: 100_000_000) }
        guard !isGone, !progress.isCancelled else { return false }
        let added = edit("Add captions") { try $0.addCaptions(timed: captions, style: style) }
        if !added { message = "Couldn't put the captions on the timeline." }
        return added
    }

    /// Ready-made caption looks for a style picker (`CaptionPreset`: `id`, `name`, `style`). Pass a preset's
    /// `style` to `generateCaptions(style:)` or `restyleCaptions(trackID:style:)`.
    static var captionPresets: [CaptionPreset] { CaptionStyle.presets }

    /// Gives every caption on a track another look at once (one undo step, "Caption style"): the style's `title`
    /// look and `verticalPosition`; the words and their timing stay. False, with `message`, when the track has no
    /// captions or is locked.
    @discardableResult
    func restyleCaptions(trackID: UUID, style: CaptionStyle) -> Bool {
        let done = edit("Caption style") { try $0.restyleCaptions(trackID: trackID, style: style) }
        if !done { message = "Couldn't change the captions' style." }
        return done
    }

    /// The selected title (or caption) with another look, keeping its words and their timing. One undo step.
    func setSelectedTitleLook(_ look: TitleContent) {
        guard let id = selection, let title = project.clip(id)?.title else { return }
        edit("Title style") { try $0.setTitle(id, title.withLook(of: look)) }
    }

    /// Stops making captions; `generateCaptions` then returns false and nothing is added.
    func cancelCaptions() {
        captionProgress.cancel()
    }
}
