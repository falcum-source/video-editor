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
    /// The style's clean-up language is the locale's when not set. With `onDeviceOnly`, a language that would
    /// need Apple's servers is refused instead (privacy).
    @MainActor
    func generateCaptions(locale: Locale = .current, style: CaptionStyle = CaptionStyle(),
                          listenTo choice: CaptionAudioChoice = .automatic,
                          onDeviceOnly: Bool = CaptionSpeechPrivacy.localOnly(),
                          hiding previous: [Track] = []) async -> Bool {
        var style = style
        let progress = captionProgress
        guard progress.begin() else { return false }
        defer { progress.end() }
        let reviewed = project
        guard CaptionInputs.canListen(choice, in: reviewed) else {
            message = "No enabled audio clips to listen to. Check the clip and track choices."
            return false
        }
        guard !Task.isCancelled, !isGone else { return false }
        let allowed = await TimelineTranscriber.requestPermission()
        guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
        guard allowed else {
            message = TimelineTranscriber.Failure.notAllowed.errorDescription
            return false
        }
        // The media must be open, or the timeline would be silent; and files from before sound tracks were
        // noted are read now, so their microphone track can be found.
        await open()
        guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
        await fillAudioStreams()
        guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
        let timeline = project
        guard CaptionInputs.match(timeline, reviewed, allowingDiscovery: true),
              CaptionInputs.canListen(choice, in: timeline) else {
            message = "The audio changed. Choose what to listen to again."
            return false
        }
        var tries: [Project] = [timeline.captionListening(choice)]
        if choice == .automatic, tries[0] != timeline { tries.append(timeline) }
        let rate = timeline.settings.frameRate
        let report = progress.reporter()
        var words: [TranscribedWord] = []
        var firstGap: Time?
        var failure: Error?
        for (n, listening) in tries.enumerated() {
            guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
            guard CaptionInputs.match(project, timeline) else {
                message = "The timeline changed during recognition. Generate captions again."
                return false
            }
            if let changed = CaptionInputs.unverifiedRecording(in: listening, matches: { item in
                library.entry(item.id)?.matchesCensorTracks(of: item) == true
            }) {
                message = "Can’t verify the audio tracks in “\(changed.name)”. Restore the original recording and reopen the project."
                return false
            }
            guard let built = CompositionBuilder.build(listening, library: library, filler: nil) else {
                failure = TimelineTranscriber.Failure.noSound
                continue
            }
            // A second try (everything) has the bar's second half.
            let from = Double(n) / Double(tries.count), part = 1 / Double(tries.count)
            let job = Task {
                try await TimelineTranscriber.listen(built, locale: locale, onDeviceOnly: onDeviceOnly,
                                                      watchPrivacy: true) { report(from + part * $0) }
            }
            progress.attach(job)
            do {
                let outcome = try await withTaskCancellationHandler {
                    try await job.value
                } onCancel: {
                    job.cancel()
                }
                if style.cleanup.language.isEmpty && !outcome.words.isEmpty {
                    style.cleanup.language = outcome.locale.identifier
                }
                words = outcome.words
                firstGap = outcome.firstPossibleGap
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
        while isDragging, !Task.isCancelled, !progress.isCancelled { try? await Task.sleep(nanoseconds: 100_000_000) }
        guard !isGone, !progress.isCancelled, !Task.isCancelled else { return false }
        guard CaptionInputs.match(project, timeline) else {
            message = "The timeline changed during recognition. Generate captions again."
            return false
        }
        let added = addReviewedCaptions(captions, style: style, hiding: previous)
        if added, let firstGap {
            message = "Captions added. Check \(rate.timecode(firstGap)) for possible missed speech. Try another audio track if words are missing."
        }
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
        let done = edit("Caption style") { project in
            try project.restyleCaptions(trackID: trackID, style: style)
            CaptionTimelineBounds.ensureVisible(trackID: trackID, in: &project)
        }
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

    // MARK: Languages

    /// The languages captions can be made in, for a picker (the user's own first; `onDevice` marks the private,
    /// offline ones). Asks the recogniser about each language: keep the list rather than reading it every redraw.
    static func captionLanguages() -> [RecognitionLanguage] { TimelineTranscriber.languages() }

    // MARK: From the transcript, cutting again, speakers

    /// Captions from the timeline's transcript (text-based editing: `transcribeTimeline` first) rather than a new
    /// listen: the words' speakers are kept, so with `style.speakerStyles` (or `withSpeakerColors`) each speaker
    /// has a colour and place. One undo step ("Add captions"). False, with `message`, when there are no words.
    @discardableResult
    func captionsFromTranscript(style: CaptionStyle = CaptionStyle(), allowPartial: Bool = false,
                                hiding previous: [Track] = []) -> Bool {
        if !allowPartial, let warning = captionTranscriptWarning {
            message = warning + " Open Auto captions and choose Timeline audio to listen again."
            return false
        }
        let spoken = savedCaptionWords
        do {
            try transcripts.checkCurrent(Set(spoken.map(\.mediaID)))
        } catch {
            message = error.localizedDescription
            return false
        }
        let words = Project.captionWords(spoken)
        guard !words.isEmpty else {
            message = untranscribedMedia.isEmpty ? "No speech was found on the timeline."
                : "Transcribe the timeline first (Text panel), then make captions from it."
            return false
        }
        var style = style
        if style.cleanup.language.isEmpty, let first = spoken.first,
           let locale = transcripts.all[first.mediaID]?.locale {
            style.cleanup.language = locale
        }
        let captions = Project.timedCaptionLines(words, style: style, frameRate: project.settings.frameRate)
        guard !captions.isEmpty else {
            message = "No speech was found on the timeline."
            return false
        }
        return addReviewedCaptions(captions, style: style, hiding: previous)
    }

    var savedCaptionWords: [TimelineWord] {
        CaptionTranscript.words(project, files: transcripts.all)
    }

    var captionTranscriptWarning: String? {
        CaptionGenerationReview.warning(in: project, transcripts: transcripts.all)
    }

    private func addReviewedCaptions(_ captions: [TimedCaption], style: CaptionStyle, hiding previous: [Track]) -> Bool {
        let captions = CaptionTimelineBounds.fit(captions, in: project)
        guard !captions.isEmpty else {
            message = "No captions fit in the current edit."
            return false
        }
        let match = CaptionGenerationReview.duplicate(captions, in: project)
        if let match, !(previous.contains(match) && previous.count > 1) {
            message = "These captions already exist on “\(match.name)”" + (match.hidden ? " (hidden)." : ".")
                + " Choose the track to change its style or timing. No track was added."
            return false
        }
        let added = edit(match == nil ? "Add captions" : "Show matching captions") { p in
            for old in previous where old.id != match?.id {
                guard let index = p.tracks.firstIndex(where: { $0.id == old.id }), p.tracks[index] == old,
                      CaptionGenerationReview.canHide(old) else { throw EditError.trackLocked }
                p.tracks[index].hidden = true
            }
            if match == nil { try CaptionTimelineBounds.add(captions, style: style, to: &p) }
        }
        if !added { message = "Couldn't put the captions on the timeline. Check the existing tracks and try again." }
        return added
    }

    /// Cuts a captions track again with other rules (mode, lines, words, timing, clean-up), one undo step
    /// ("Caption timing"). Fixes typed into the captions are kept; with `keepLooks` each new caption keeps the look
    /// and place of the one its first word was in. False, with `message`, when it can't be done.
    @discardableResult
    func resegmentCaptions(trackID: UUID, style: CaptionStyle, keepLooks: Bool = true) -> Bool {
        let preview = CaptionTimingPreview(.init(project: project, trackID: trackID, style: style))
        if let issue = preview.issue { message = issue; return false }
        let done = editProject("Caption timing") { try preview.apply(to: &$0, keepLooks: keepLooks) }
        if !done { message = "Couldn't cut the captions again. Is the track locked?" }
        return done
    }

    /// Says who speaks in a caption (nil: nobody in particular); with a style, it takes that speaker's look and
    /// place. One undo step ("Caption speaker").
    @discardableResult
    func setCaptionSpeaker(_ clipID: UUID, speaker: Int?, style: CaptionStyle? = nil) -> Bool {
        proEdit("Caption speaker") { try $0.setCaptionSpeaker(clipID, speaker: speaker, style: style) }
    }

    /// The captions track an action works on: the selected caption's track, else the top captions track.
    var targetCaptionTrack: UUID? {
        if let id = selection, let track = project.tracks.first(where: { $0.clips.contains { $0.id == id } }),
           track.kind == .video, project.clip(id)?.title != nil {
            return track.id
        }
        return project.captionTracks.first?.id
    }

    /// Caption words only keep a speaker number. When recordings disagree, avoid attributing
    /// everyone's words to whichever recording happened to be read first.
    var captionSpeakerNames: [Int: String] {
        var names: [Int: String] = [:]
        var conflicts = Set<Int>()
        for transcript in transcripts.all.values {
            for (index, name) in transcript.speakers.prefix(64).enumerated() {
                let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
                let fallback = "Speaker \(index + 1)"
                guard !clean.isEmpty, !conflicts.contains(index) else { continue }
                if let known = names[index], known != fallback, known != clean {
                    guard clean != fallback else { continue }
                    conflicts.insert(index)
                    names[index] = fallback
                } else {
                    names[index] = clean
                }
            }
        }
        return names
    }

    // MARK: Swear words

    /// Where the swear words of a captions track (nil: the top one) are said, on whole frames: for bleeps.
    func captionBleepRanges(trackID: UUID? = nil, cleanup: CaptionCleanup = CaptionCleanup()) -> [TimeRange] {
        guard let id = trackID ?? project.captionTracks.first?.id else { return [] }
        return (try? project.bleepRanges(trackID: id, cleanup: cleanup)) ?? []
    }

    /// A red "Bleep" marker where each swear word of a captions track is said (one undo step, "Mark swear
    /// words"); markers already there are not doubled. Gives how many were added.
    @discardableResult
    func addBleepMarkers(trackID: UUID? = nil, cleanup: CaptionCleanup = CaptionCleanup()) -> Int {
        let ranges = captionBleepRanges(trackID: trackID, cleanup: cleanup)
        guard !ranges.isEmpty else {
            message = "No swear words were found in the captions."
            return 0
        }
        var added = 0
        edit("Mark swear words") { p in
            for r in ranges where !p.markers.contains(where: { $0.time == r.start && $0.name == "Bleep" }) {
                p.addMarker(at: r.start, name: "Bleep", color: .red)
                added += 1
            }
        }
        return added
    }
}

/// Auto captions can also run from a command without showing the sheet.
enum CaptionSpeechPrivacy {
    static let key = "captions.onDeviceOnly"
    static let initial = true

    static func localOnly(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? initial
    }
}

enum CaptionGenerationReview {
    /// Match script as well as speech. For example zh-Hant-TW may be offered
    /// as zh-TW. A local Simplified recognizer should never take its place.
    static func language(for id: String, available: [RecognitionLanguage]) -> RecognitionLanguage? {
        func key(_ value: String) -> String {
            value.replacingOccurrences(of: "_", with: "-").lowercased()
        }
        let target = key(id)
        if let match = available.first(where: { key($0.id) == target }) { return match }
        let wanted = Locale.Language(identifier: target)
        guard let base = wanted.languageCode else { return nil }
        let same = available.filter {
            let candidate = Locale.Language(identifier: $0.id)
            return candidate.languageCode == base && candidate.script == wanted.script
        }
        if let region = wanted.region, let match = same.first(where: {
            Locale.Language(identifier: $0.id).region == region
        }) { return match }
        return same.first(where: { $0.onDevice }) ?? same.first
    }

    static func canHide(_ track: Track) -> Bool {
        track.isCaptions && !track.locked && !track.hidden &&
            track.clips.allSatisfy { $0.title != nil && $0.graphic == nil }
    }

    /// The recogniser can return a slightly different start or punctuation after a second listen.
    static func duplicate(_ captions: [TimedCaption], in project: Project) -> Track? {
        let tracks = project.captionTracks
        guard !tracks.isEmpty, let first = captions.first, let last = captions.last else { return nil }
        func normalized(_ text: String) -> String {
            let punctuation = CharacterSet(charactersIn: ".,!?。！？")
            return text.lowercased().split(whereSeparator: \.isWhitespace)
                .map { $0.trimmingCharacters(in: punctuation) }.joined(separator: " ")
        }
        let text = normalized(captions.map(\.text).joined(separator: " "))
        // Retiming a middle take can move the words without changing the text or
        // the outer bounds. Expand phrases as Project.titleWords does. For untimed
        // titles only the line's first token has a known start.
        typealias Cue = (speaker: Int?, start: Time?)
        func untimed(_ text: String, at start: Time) -> [Cue] {
            text.split(whereSeparator: \.isWhitespace).indices.map { (nil, $0 == 0 ? start : nil) }
        }
        let requested = captions.flatMap { caption -> [Cue] in
            if caption.words.isEmpty { return untimed(caption.text, at: caption.range.start) }
            return caption.words.flatMap { word -> [Cue] in
                let count = word.text.split(whereSeparator: \.isWhitespace).count
                guard count > 0 else { return [] }
                let step = word.duration.flicks / Int64(count)
                return (0..<count).map { index in
                    let start = word.start + Time(flicks: Int64(index) * step)
                    return (word.speaker, start.clamped(caption.range.start, caption.range.end))
                }
            }
        }
        let tolerance = Time(seconds: 0.35).flicks
        // Prefer visible matches so a hidden copy cannot block consolidating duplicate tracks.
        let ordered = tracks.filter { !$0.hidden } + tracks.filter(\.hidden)
        return ordered.first { track in
            let titles = track.clips.filter { $0.title != nil }
            guard let start = titles.first?.start, let end = titles.last?.end,
                  abs((start - first.range.start).flicks) <= tolerance,
                  abs((end - last.range.end).flicks) <= tolerance else { return false }
            let existing = titles.compactMap(\.title)
            guard normalized(existing.map(\.text).joined(separator: " ")) == text else { return false }
            let saved = titles.flatMap { clip -> [Cue] in
                guard let title = clip.title else { return [] }
                if title.words.isEmpty { return untimed(title.text, at: clip.start) }
                return title.words.map { word in
                    (word.speaker, clip.timelineTime(atSource: word.start).clamped(clip.start, clip.end))
                }
            }
            guard saved.count == requested.count else { return false }
            return zip(saved, requested).allSatisfy { old, new in
                guard old.speaker == new.speaker else { return false }
                guard let a = old.start, let b = new.start else { return true }
                return abs((a - b).flicks) <= tolerance
            }
        }
    }

    /// Short speech or long silence can be intentional. Ask before trusting a partial cached recording.
    static func warning(in project: Project, transcripts: [UUID: Transcript]) -> String? {
        var missing = false, found = false, saved = false
        for passage in CaptionTranscript.passages(in: project) {
            guard let file = transcripts[passage.first.mediaID] else { missing = true; continue }
            saved = true
            let words = passage.words(file)
            guard let first = words.first, let last = words.last else { missing = true; continue }
            found = true
            guard passage.duration >= Time(seconds: 20) else { continue }
            let span = TimeRange(start: first.start, end: last.end)
            let gaps = TranscriptCoverage.gaps(in: span, words: words.lazy.map(\.range))
            let covered = gaps.reduce(span.duration) { $0 - $1.duration }
            if covered < passage.duration.scaled(by: 0.25) {
                return "Saved words cover only a short part of a recording. The rest may be silent or missing."
            }
        }
        if saved && !found { return "The saved transcripts contain no words in the current edit. Choose Timeline audio to listen again." }
        if missing && found { return "Some clips have no saved words. They won’t be captioned." }
        return nil
    }
}
