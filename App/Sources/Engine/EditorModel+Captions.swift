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
                          hiding previous: [Track] = [], reviewInSheet: Bool = false,
                          followSpeaker: Bool? = nil) async -> Bool {
        var style = style
        let dialogue = GameDialogue.matches(style.title)
        let tracking = dialogue && (followSpeaker ?? style.followSpeaker)
        style.followSpeaker = tracking
        let progress = captionProgress
        guard progress.begin() else { return false }
        defer { progress.end() }
        let reviewed = project, reviewedPath = timelinePath
        guard CaptionInputs.canListen(choice, in: reviewed) else {
            message = "No enabled audio clips to listen to. Check the clip and track choices."
            return false
        }
        guard !Task.isCancelled, !isGone else { return false }
        let sources = CaptionAudioGuard(reviewed, library: library)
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
        guard timelinePath == reviewedPath, CaptionInputs.match(timeline, reviewed, allowingDiscovery: true),
              CaptionInputs.canListen(choice, in: timeline) else {
            message = "The audio changed. Choose what to listen to again."
            return false
        }
        var tries: [Project] = [timeline.captionListening(choice)]
        if choice == .automatic, tries[0] != timeline { tries.append(timeline) }
        let rate = timeline.settings.frameRate
        let report = progress.reporter(), onWindow = progress.windowReporter()
        var words: [TranscribedWord] = []
        var gaps: [TimeRange] = []
        var failure: Error?
        var provisional: [TimeRange] = []
        for (n, routed) in tries.enumerated() {
            guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
            guard timelinePath == reviewedPath, CaptionInputs.match(project, timeline) else {
                message = "The timeline changed during recognition. Generate captions again."
                return false
            }
            let listening = CaptionInputs.speechMix(routed)
            guard await prepareCaptionAudio(listening) else { return false }
            guard timelinePath == reviewedPath, CaptionInputs.match(project, timeline) else {
                message = "The audio changed. Choose what to listen to again."
                return false
            }
            let pinned: ExportAudioSources
            do { pinned = try sources.capture(listening) }
            catch {
                message = error.localizedDescription
                return false
            }
            let verified = await sources.isCurrent()
            guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
            guard verified, timelinePath == reviewedPath, CaptionInputs.match(project, timeline) else {
                message = CaptionAudioGuard.Changed().errorDescription
                return false
            }
            if pinned.inputs.isEmpty {
                failure = failure ?? TimelineTranscriber.Failure.noSound
                continue
            }
            guard let built = CompositionBuilder.build(listening, library: library, filler: nil, exportAudio: pinned) else {
                message = "Couldn’t read all selected audio. Check the recordings and wait for reversed clips to finish."
                return false
            }
            // A second try (everything) has the bar's second half.
            let from = Double(n) / Double(tries.count), part = 1 / Double(tries.count)
            let job = Task {
                try await TimelineTranscriber.listen(built, locale: locale, onDeviceOnly: onDeviceOnly || dialogue,
                                                      watchPrivacy: true, gameDialogue: dialogue, onWindow: onWindow) {
                    report((from + part * $0) * (tracking ? 0.75 : 1))
                }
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
                provisional = outcome.provisional
                gaps = SpeechPass.listeningGaps(outcome.possibleGaps + outcome.quietGaps, earlier: gaps, words: words)
                // A silent full mix can follow speech detected on a voice-only pass.
                if words.isEmpty, !gaps.isEmpty, outcome.failure == nil {
                    failure = TimelineTranscriber.Failure.speechNotRecognized(language: TimelineTranscriber.name(of: outcome.locale))
                } else {
                    failure = TimelineTranscriber.explain(outcome)
                }
            } catch is CancellationError {
                return false
            } catch TimelineTranscriber.Failure.timedOut {
                // An unresponsive service will not improve with a wider mix.
                failure = TimelineTranscriber.Failure.timedOut
                break
            } catch let changed as CaptionAudioGuard.Changed {
                if !progress.isCancelled, !Task.isCancelled, !isGone { message = changed.errorDescription }
                return false
            } catch {
                failure = error
            }
            if progress.isCancelled { return false }
            if !words.isEmpty { break }
        }
        guard !progress.isCancelled else { return false }
        // A drag takes every change into its own undo step: this waits for its end.
        while isDragging, !isGone, !Task.isCancelled, !progress.isCancelled { try? await Task.sleep(nanoseconds: 100_000_000) }
        guard await sources.isCurrent() else {
            if !progress.isCancelled, !Task.isCancelled, !isGone {
                message = "A recording changed. Check the audio and generate captions again."
            }
            return false
        }
        guard !isGone, !progress.isCancelled, !Task.isCancelled else { return false }
        guard timelinePath == reviewedPath, CaptionInputs.match(project, timeline) else {
            message = "The timeline changed during recognition. Generate captions again."
            return false
        }
        if words.isEmpty {
            if let failure {
                message = (failure as? LocalizedError)?.errorDescription
                    ?? TimelineTranscriber.Failure.recognitionFailedBecause(failure.localizedDescription).errorDescription
            } else {
                message = "No speech was found on the timeline (\(TimelineTranscriber.name(of: locale)))."
            }
            retainRetryGaps(gaps, for: timeline, path: reviewedPath)
            return false
        }
        if let first = provisional.first, !previous.isEmpty {
            guard await sources.isCurrent(), !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
            message = "The recognizer did not confirm words near \(rate.timecode(first.start)). Kept your current captions."
            retainRetryGaps(gaps + provisional, for: timeline, path: reviewedPath)
            return false
        }
        let request = CaptionGeneration(project: project, path: timelinePath, style: style, previous: previous, files: nil)
        let added = await prepareCaptions(request, heard: words, sources: sources, provisional: provisional)
        guard added else {
            guard !progress.isCancelled, !Task.isCancelled, !isGone, await sources.isCurrent() else { return false }
            retainRetryGaps(gaps + provisional, for: timeline, path: reviewedPath)
            return false
        }
        let oldTracks = Set(timeline.tracks.map(\.id))
        let newTrack = project.tracks.first { !oldTracks.contains($0.id) }
        let drafts = newTrack.map { CaptionDraft.lines(in: $0, windows: provisional) } ?? []
        if drafts.isEmpty { gaps += provisional }
        progress.rememberGaps(gaps, drafts: drafts, in: self)
        if !reviewInSheet, let first = drafts.first {
            message = "Captions added with unconfirmed words near \(rate.timecode(first.start)). Open Auto captions → Review captions before editing."
        } else if !reviewInSheet, let firstGap = progress.reviewGaps.first?.start {
            message = "Captions added. Check \(rate.timecode(firstGap)) for possible missed speech. Try another audio track if words are missing."
        }
        return true
    }

    /// The player may show a rough reverse preview without sound. A transcript
    /// made then could silently omit an entire conversation. Wait only for the
    /// selected sources and leave the shared player jobs alone on cancellation.
    @MainActor
    private func prepareCaptionAudio(_ listening: Project) async -> Bool {
        let required = CaptionInputs.reverseAudio(in: listening)
        let progress = captionProgress
        if required.keys.contains(where: { library.reversed.entry($0) == nil }) {
            progress.isPreparingAudio = true
            defer { progress.isPreparingAudio = false }
            prepareReversedMedia()
            while required.keys.contains(where: { reverseProgress.jobs[$0] != nil }) {
                guard !isGone, !Task.isCancelled, !progress.isCancelled else { return false }
                do { try await Task.sleep(nanoseconds: 80_000_000) } catch { return false }
            }
        }
        guard !isGone, !Task.isCancelled, !progress.isCancelled else { return false }
        for (id, streams) in required {
            guard let copy = library.reversed.entry(id), streams.allSatisfy({ copy.audio(stream: $0) != nil }) else {
                message = "Reversed audio is unavailable. Check the recording or choose another audio track."
                return false
            }
        }
        return true
    }

    /// An empty or duplicate answer makes no edit. Keep the previous review
    /// and add any new evidence only while the listened-to edit is current.
    @MainActor
    func retainRetryGaps(_ gaps: [TimeRange], for timeline: Project, path: [UUID]) {
        let progress = captionProgress
        guard !gaps.isEmpty, progress.isRunning, !progress.isCancelled, !Task.isCancelled,
              !isGone, !isDragging, path == timelinePath, CaptionInputs.match(project, timeline),
              let first = SpeechPass.reviewGaps(gaps, duration: timeline.duration).first else { return }
        progress.rememberGaps(progress.reviewGaps + gaps, drafts: progress.reviewDrafts, in: self)
        let time = timeline.settings.frameRate.timecode(first.start)
        let action = progress.reviewDrafts.isEmpty ? "Review possible gaps" : "Review captions"
        message = (message ?? "No captions added.") + " Check \(time) in Auto captions → \(action)."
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
            GameDialogue.finish(in: &project, trackID: trackID, style: style)
            CaptionTimelineBounds.ensureVisible(trackID: trackID, in: &project)
        }
        if !done { message = "Couldn't change the captions' style." }
        return done
    }

    /// The selected title (or caption) with another look, keeping its words and their timing. One undo step.
    func setSelectedTitleLook(_ look: TitleContent) {
        guard let id = selection, let title = project.clip(id)?.title else { return }
        var result = title.withLook(of: look)
        if GameDialogue.matches(result) {
            let ink = GameDialogue.matches(title) ? title.outline : nil
            GameDialogue.apply(ink ?? GameDialogue.color(for: GameDialogue.primary(in: title)), to: &result)
        }
        edit("Title style") { try $0.setTitle(id, result) }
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
        let request = CaptionGeneration(project: project, path: timelinePath, style: style, previous: previous,
                                        files: transcripts.all)
        do {
            let prepared = try request.prepare(allowPartial: allowPartial)
            try transcripts.checkCurrent(prepared.recordings)
            return publishCaptions(prepared)
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    /// The panel and command both run the expensive placement off the main actor.
    @MainActor
    func generateTranscriptCaptions(style: CaptionStyle, allowPartial: Bool = false,
                                    hiding previous: [Track] = [], followSpeaker: Bool? = nil, nested: Bool = false) async -> Bool {
        guard !isGone, !Task.isCancelled, captionProgress.begin() else { return false }
        defer { captionProgress.end() }
        var style = style
        style.followSpeaker = GameDialogue.matches(style.title) && (followSpeaker ?? style.followSpeaker)
        let routes = nested ? Dictionary(uniqueKeysWithValues: transcripts.all.keys.compactMap { id in
            transcripts.sourceStreams(id).map { (id, $0) }
        }) : nil
        let request = CaptionGeneration(project: project, path: timelinePath, style: style, previous: previous,
                                        files: transcripts.all, nestedRoutes: routes)
        return await prepareCaptions(request, allowPartial: allowPartial)
    }

    var savedCaptionWords: [TimelineWord] {
        CaptionTranscript.words(project, files: transcripts.all)
    }

    var captionTranscriptWarning: String? {
        CaptionGenerationReview.warning(in: project, transcripts: transcripts.all)
    }

    @MainActor
    private func prepareCaptions(_ request: CaptionGeneration, heard: [TranscribedWord] = [],
                                 allowPartial: Bool = false, sources: CaptionAudioGuard? = nil,
                                 provisional: [TimeRange] = []) async -> Bool {
        let progress = captionProgress
        let ledger = store.captionDrafts(request.project.id)
        let worker = Task.detached(priority: .userInitiated) {
            let result = try request.prepare(heard: heard, allowPartial: allowPartial)
            try Task.checkCancellation()
            // Write before publication so a crash after autosave still leaves
            // reminders. A cancelled run's new clip IDs can never match.
            if !provisional.isEmpty {
                let previous = Set(request.project.tracks.map(\.id))
                if let track = result.project.tracks.first(where: { !previous.contains($0.id) }) {
                    let rows = CaptionDraft.lines(in: track, windows: provisional)
                    do { try ledger.record(rows, in: result.project) }
                    catch { return (result, false) }
                }
            }
            return (result, true)
        }
        progress.attach(worker, placing: true)
        do {
            let (preparedCaptions, saved) = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: { worker.cancel() }
            var result = preparedCaptions
            var placementNote: String?
            var tracked: DialogueTracking.Result?
            if request.style.followSpeaker, GameDialogue.matches(request.style.title), let id = result.newTrackID {
                guard !isGone, !Task.isCancelled, !progress.isCancelled else { return false }
                guard request.isCurrent(in: project, path: timelinePath, transcripts: transcripts.all) else {
                    message = "The timeline or transcript changed. Generate captions again."
                    return false
                }
                let prepared = result.project
                let report = progress.reporter()
                let start = request.files == nil ? 0.75 : 0
                let tracking = Task { [library] in
                    try await DialogueTracking.follow(project: prepared, trackID: id, library: library, style: request.style) {
                        report(start + (1 - start) * $0)
                    }
                }
                progress.attach(tracking, placing: true, following: true)
                let placement = try await withTaskCancellationHandler {
                    try await tracking.value
                } onCancel: { tracking.cancel() }
                tracked = placement
                result.project = placement.project
                if placement.limited {
                    placementNote = "Tracked \(placement.followed) of \(placement.total) captions. Unscanned shots use bottom centre."
                } else if placement.followed == 0 {
                    placementNote = "Captions added at bottom centre. No clear subject to follow."
                }
            }
            while isDragging, !isGone, !Task.isCancelled, !progress.isCancelled {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            // A second editor can change saved words without updating this
            // window. Check the on-disk transcript off the main actor as well.
            for id in result.recordings {
                guard !isGone, !progress.isCancelled, !Task.isCancelled else { return false }
                try await transcripts.checkForAudition(id)
                if let routes = request.nestedRoutes {
                    guard let route = routes[id], let item = request.project.mediaItem(id),
                          let tracks = item.audioStreams, !tracks.isEmpty, tracks.allSatisfy({ $0.trackID > 0 }),
                          let entry = library.reviewedAudio(item, streams: route), entry.matchesCensorTracks(of: item),
                          let revision = entry.fileIdentity,
                          transcripts.reviewedNestedSource(id, url: library.url(item), revision: revision, route: route)
                    else { throw NestedCaptionInput.Issue.changed }
                }
            }
            try await tracked?.validate(in: library)
            if let sources, !(await sources.isCurrent()) { throw CaptionAudioGuard.Changed() }
            guard !isGone, !progress.isCancelled, !Task.isCancelled else { return false }
            guard !isDragging, request.isCurrent(in: project, path: timelinePath, transcripts: transcripts.all) else {
                message = "The timeline or transcript changed. Generate captions again."
                return false
            }
            guard publishCaptions(result) else { return false }
            if let placementNote { message = placementNote }
            if !saved { progress.draftWarning = "Couldn’t save draft reminders. Review these lines before leaving." }
            return true
        } catch {
            if !isGone, !Task.isCancelled, !progress.isCancelled, !(error is CancellationError) {
                message = error.localizedDescription
            }
            return false
        }
    }

    private func publishCaptions(_ result: CaptionGeneration.Result) -> Bool {
        let added = edit(result.undoName) { $0 = result.project }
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
        proEdit("Caption speaker") { project in
            guard let title = project.clip(clipID)?.title, GameDialogue.matches(title) else {
                try project.setCaptionSpeaker(clipID, speaker: speaker, style: style)
                return
            }
            // Reassign only the speaker and ink. A style change here would
            // reset the tracked position or restore a fade on a direct cut.
            try project.setCaptionSpeaker(clipID, speaker: speaker)
            guard var changed = project.clip(clipID)?.title else { throw Project.LookError.notATitle }
            GameDialogue.apply(GameDialogue.ink(speaker, style: style ?? GameDialogue.preset.style), to: &changed)
            try project.setTitle(clipID, changed)
        }
    }

    /// The captions track an action works on: the selected caption's track, else the top captions track.
    var targetCaptionTrack: UUID? {
        if let id = selection, let track = project.tracks.first(where: { $0.clips.contains { $0.id == id } }),
           track.kind == .video, project.clip(id)?.title != nil {
            return track.id
        }
        return project.captionTracks.first?.id
    }

    var captionSpeakerNames: [Int: String] { transcripts.captionSpeakerNames(in: project) }

    func captionSpeakerNames(on track: UUID) -> [Int: String] {
        transcripts.captionSpeakerNames(in: project, track: track)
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
        let preference = SpeechLocalePreference(id)
        return available.compactMap { option -> (RecognitionLanguage, Int)? in
            guard let rank = preference.rank(option.id) else { return nil }
            return (option, rank)
        }.min { a, b in
            a.1 == b.1 ? a.0.onDevice && !b.0.onDevice : a.1 < b.1
        }?.0
    }

    static func canHide(_ track: Track) -> Bool {
        track.isCaptions && !track.locked && !track.hidden &&
            track.clips.allSatisfy { $0.title != nil && $0.graphic == nil }
    }

    /// The recogniser can return a slightly different start or punctuation after a second listen.
    /// Saved words can carry intentional case and punctuation corrections.
    static func duplicate(_ captions: [TimedCaption], in project: Project, fromTranscript: Bool = false) -> Track? {
        let tracks = project.captionTracks
        guard !tracks.isEmpty, let first = captions.first, let last = captions.last else { return nil }
        func normalized(_ text: String) -> String {
            if fromTranscript { return text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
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
