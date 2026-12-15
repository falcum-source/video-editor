import EditorCore
import Foundation

// Automatic captions: the timeline's speech, heard by Apple's speech recogniser, as title clips on a new
// "Captions" video track on top. Screens observe `model.captionProgress` (`fraction` 0…1, `isRunning`) for a bar.
extension EditorModel {
    /// Listens to the whole timeline's sound and puts what is said on it as captions, one undo step ("Add
    /// captions"). Asks for speech recognition the first time. False, with `message` saying why, when no captions
    /// were added (also when cancelled, then without a message). The captions are timed to the timeline as it was
    /// when this started.
    ///
    /// `listenTo`: which sound (CaptionListening.swift). `.automatic` hears the voice streams of game recordings
    /// (a microphone or voice chat on a sound track of its own) instead of the game, and the rest as it plays; when
    /// that finds no words it listens again to everything as it plays. `.tracks` for the tracks a picker chose
    /// (`captionAudioSources`). A language that isn't offered is heard in the same language of another region.
    @MainActor
    func generateCaptions(locale: Locale = .current, style: CaptionStyle = CaptionStyle(),
                          listenTo choice: CaptionAudioChoice = .automatic) async -> Bool {
        let progress = captionProgress
        guard progress.begin() else { return false }
        defer { progress.end() }
        guard await TimelineTranscriber.requestPermission() else {
            message = TimelineTranscriber.Failure.notAllowed.errorDescription
            return false
        }
        // The media must be open, or the timeline would be silent; and files from before sound tracks were
        // noted are read now, so their microphone track can be found.
        await open()
        await fillAudioStreams()
        guard !progress.isCancelled else { return false }
        let timeline = project
        var tries: [Project] = [timeline.captionListening(choice)]
        if choice == .automatic, tries[0] != timeline { tries.append(timeline) }
        let rate = timeline.settings.frameRate
        let report = progress.reporter()
        var words: [TranscribedWord] = []
        var failure: Error?
        for (n, listening) in tries.enumerated() {
            guard let built = CompositionBuilder.build(listening, library: library, filler: nil) else {
                failure = TimelineTranscriber.Failure.noSound
                continue
            }
            // A second try (everything) has the bar's second half.
            let from = Double(n) / Double(tries.count), part = 1 / Double(tries.count)
            let job = Task { try await TimelineTranscriber.listen(built, locale: locale) { report(from + part * $0) } }
            progress.attach(job)
            do {
                let outcome = try await job.value
                words = outcome.words
                failure = TimelineTranscriber.explain(outcome)
            } catch is CancellationError {
                return false
            } catch {
                failure = error
            }
            if progress.isCancelled { return false }
            if !words.isEmpty { break }
        }
        if words.isEmpty {
            if let failure {
                message = (failure as? LocalizedError)?.errorDescription
                    ?? TimelineTranscriber.Failure.recognitionFailedBecause(failure.localizedDescription).errorDescription
            } else {
                message = "No speech was found on the timeline (\(TimelineTranscriber.name(of: locale)))."
            }
            return false
        }
        guard !progress.isCancelled else { return false }
        // With the heard words' timing, so word-by-word styles follow the speech.
        let captions = Project.timedCaptionLines(words, style: style, frameRate: rate)
        guard !captions.isEmpty else {
            message = "No speech was found on the timeline (\(TimelineTranscriber.name(of: locale)))."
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
