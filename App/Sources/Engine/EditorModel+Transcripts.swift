import AVFoundation
import EditorCore
import Foundation

/// A queued filesystem event from a previous recording must not cancel
/// another file in the same transcription run.
@MainActor
private final class SpeechWatchLifetime {
    var active = true
}

extension MediaLibrary.Loaded {
    func requireCurrentSpeechSource() async throws {
        try Task.checkCancellation()
        guard let fileIdentity, await MediaFileIdentity.read(asset.url) == fileIdentity else {
            throw SpeakerMicrophones.Failure.changed
        }
        try Task.checkCancellation()
    }
}

// Text-based editing (as Premiere's Text panel). Each media file is transcribed once (`transcribe(mediaID:)`), its
// words kept beside the project in the file's own time (`transcripts`); the timeline's words
// (`timelineTranscript`) follow every edit. Deleting or lifting a run of words cuts the timeline there; words chosen
// in a file's transcript go on the timeline as an insert. Screens observe `model.transcripts` (a transcript
// arrived) and `model.transcriptProgress` (`fraction` 0…1, `isRunning`) for a bar. Word runs are index ranges into
// `timelineTranscript` as it is when the call is made.
extension EditorModel {
    // MARK: Transcripts

    /// A media file's transcript, if it has been made.
    func transcript(of mediaID: UUID) -> Transcript? { transcripts.transcript(mediaID) }

    /// Every transcribed word on the timeline being edited, in the order heard, with its clip and its time on the
    /// timeline: for a scrolling text view. Media not transcribed yet gives no words (`untranscribedMedia`).
    var timelineTranscript: [TimelineWord] { TimelineSpeech.words(project, files: transcripts.all) }

    /// The files on the timeline with sound that have no transcript yet.
    var untranscribedMedia: [UUID] { project.untranscribedMedia(transcripts.all) }

    /// Listens to a media file's speech and keeps its transcript (replacing an older one). Asks for speech
    /// recognition the first time. False, with `message` saying why, when no transcript was made (also when
    /// cancelled, then without a message). Not an undo step: nothing on the timeline changes.
    @MainActor
    @discardableResult
    func transcribe(mediaID: UUID, locale: Locale = .current) async -> Bool {
        await transcribe(transcriptRequest(source: mediaID, locale: locale))
    }

    /// Transcribes every file on the timeline that has no transcript yet, one after the other, on one bar.
    @MainActor
    @discardableResult
    func transcribeTimeline(locale: Locale = .current) async -> Bool {
        await transcribe(transcriptRequest(source: nil, locale: locale))
    }

    /// Stops transcribing; the files already done keep their transcripts.
    func cancelTranscription() { transcriptProgress.cancel() }

    @MainActor
    func transcriptRequest(source: UUID?, locale: Locale, localOnly: Bool = false) -> TranscriptRequest {
        TranscriptRequest(source: source, locale: locale, localOnly: localOnly || CaptionSpeechPrivacy.localOnly(),
                          project: project, files: transcripts.all,
                          revision: { library.entry($0)?.fileIdentity }, streams: transcripts.sourceStreams)
    }

    @MainActor
    @discardableResult
    func transcribe(_ request: TranscriptRequest,
                    review: ((TranscriptReplacement) -> Void)? = nil) async -> Bool {
        let ids = request.ids
        guard !ids.isEmpty else { return true }
        func current(_ id: UUID) -> Bool {
            request.matches(id, in: project, transcript: transcripts.transcript(id), streams: transcripts.sourceStreams(id))
        }
        let changed = "The recording or transcript changed. Check the source and try again."
        guard ids.allSatisfy(current) else { message = changed; return false }
        let progress = transcriptProgress
        guard progress.begin() else { return false }
        defer { progress.end() }
        guard await TimelineTranscriber.requestPermission() else {
            message = TimelineTranscriber.Failure.notAllowed.errorDescription
            return false
        }
        await open()
        await fillAudioStreams()
        let report = progress.reporter()
        var made = 0
        for (k, id) in ids.enumerated() {
            guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
            guard current(id) else { message = changed; return false }
            do { try transcripts.checkCurrent([id]) }
            catch { message = error.localizedDescription; return false }
            guard let item = rootProject.mediaItem(id), item.kind == .video || item.kind == .audio, item.hasAudio,
                  let entry = library.entry(id),
                  entry.asset.url.standardizedFileURL == library.url(item).standardizedFileURL else {
                if ids.count == 1 { message = TimelineTranscriber.Failure.noSound.errorDescription }
                continue
            }
            let share = 1 / Double(ids.count), done = Double(k) * share
            // A game recording's microphone alone where the file has one (AudioStreams.swift), else all its sound.
            let recorded = request.savedStreams(id)
            let voice = recorded.isEmpty ? item.likelyVoiceStreams : recorded
            let indices = voice.isEmpty ? Array(entry.streams.indices) : voice
            guard let verified = library.reviewedAudio(item, streams: indices),
                  let identity = verified.fileIdentity,
                  request.revisions[id] == nil || request.revisions[id] == identity else {
                message = changed
                return false
            }
            // A long run may include a request to Apple's speech servers.
            // Watch only the current original and stop if it changes mid-read.
            let run = progress.run
            let lifetime = SpeechWatchLifetime()
            let watch = await identity.watch(verified.asset.url) { [weak self] in
                guard lifetime.active, let self, self.transcriptProgress.run == run, self.transcriptProgress.isRunning else { return }
                self.message = changed
                self.cancelTranscription()
            }
            defer {
                lifetime.active = false
                withExtendedLifetime(watch) {}
            }
            guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
            guard watch != nil, current(id), library.entry(id)?.asset === verified.asset else {
                message = changed
                return false
            }
            let job = Task { @MainActor [self] in
                try await verified.requireCurrentSpeechSource()
                guard !progress.isCancelled, !isGone else { throw CancellationError() }
                guard current(id), library.reviewedAudio(item, streams: indices)?.asset === verified.asset else {
                    throw SpeakerMicrophones.Failure.changed
                }
                let local = request.requiresDevice(id, currentPreference: CaptionSpeechPrivacy.localOnly())
                return try await MediaTranscriber.listen(verified, locale: request.locale, streams: indices,
                                                         onDeviceOnly: local, watchPrivacy: true) {
                    report(done + share * $0)
                }
            }
            progress.attach(job)
            do {
                let outcome = try await withTaskCancellationHandler {
                    try await job.value
                } onCancel: { job.cancel() }
                guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
                try await verified.requireCurrentSpeechSource()
                guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
                guard current(id), library.reviewedAudio(item, streams: indices)?.asset === verified.asset else {
                    message = "The recording or transcript changed. Nothing was replaced for this file."
                    return false
                }
                if let draft = outcome.firstProvisional, request.replacesWords {
                    let time = project.settings.frameRate.timecode(draft)
                    message = "Speech near \(time) was provisional. Kept the saved transcript for \(item.name)."
                    return false
                }
                let result = Transcript(mediaID: id, locale: outcome.locale.identifier, heard: outcome.words)
                guard !result.words.isEmpty else { throw TimelineTranscriber.Failure.silent }
                if let missed = request.missedSavedWord(id, gaps: outcome.possibleGaps) {
                    let time = project.settings.frameRate.timecode(missed)
                    message = "Speech may be missing near \(time). Kept the saved transcript for \(item.name)."
                    return false
                }
                if let missed = request.quietLoss(in: result) {
                    if let review {
                        review(TranscriptReplacement(request: request, result: result, streams: indices,
                                                     missed: missed, run: progress.run, revision: identity))
                    } else {
                        let time = project.settings.frameRate.timecode(missed)
                        message = "Speech may be missing near \(time). Kept the saved transcript for \(item.name)."
                    }
                    return false
                }
                try transcripts.save(result, streams: indices)
                if let draft = outcome.firstProvisional {
                    message = "The recognizer did not confirm every word in \(item.name). Check the wording near \(project.settings.frameRate.timecode(draft)) in Transcript before making captions."
                } else if let gap = outcome.firstPossibleGap {
                    message = "Check \(item.name) near \(project.settings.frameRate.timecode(gap)) for possible missed speech."
                }
                made += 1
            } catch is CancellationError {
                return false
            } catch SpeakerMicrophones.Failure.changed {
                if !Task.isCancelled && !isGone { message = changed }
                return false
            } catch {
                if progress.isCancelled { return false }
                message = (error as? LocalizedError)?.errorDescription
                    ?? TimelineTranscriber.Failure.recognitionFailed.errorDescription
                if ids.count == 1 { return false }
            }
        }
        return made > 0
    }

    /// The user explicitly chose the new words after reviewing possible loss.
    /// Check both the editor and the on-disk version again after the prompt.
    @MainActor
    func acceptTranscriptReplacement(_ replacement: TranscriptReplacement) async {
        let id = replacement.result.mediaID
        let loaded = library.entry(id)
        var revision: MediaFileIdentity?
        if let loaded { revision = await MediaFileIdentity.read(loaded.asset.url) }
        guard replacement.claim(currentRun: transcriptProgress.run),
              !transcriptProgress.isCancelled, !Task.isCancelled, !isGone else { return }
        guard !transcriptProgress.isRunning, replacement.request.source == id,
              let expected = replacement.revision, revision == expected, loaded?.fileIdentity == expected,
              let item = rootProject.mediaItem(id), let current = library.reviewedAudio(item, streams: replacement.streams),
              current.asset === loaded?.asset, current.fileIdentity == expected,
              replacement.request.matches(id, in: project, transcript: transcripts.transcript(id),
                                          streams: transcripts.sourceStreams(id)) else {
            message = "The recording or transcript changed. Nothing was replaced."
            return
        }
        do { try transcripts.save(replacement.result, streams: replacement.streams) }
        catch { message = error.localizedDescription }
    }

    /// Corrects a misheard word in a file's transcript (not an undo step; the words' timing stays).
    func correctTranscriptWord(mediaID: UUID, index: Int, to text: String) {
        guard var t = transcripts.transcript(mediaID), t.words.indices.contains(index) else { return }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        t.words[index].text = cleaned
        do { try transcripts.save(t) }
        catch { message = error.localizedDescription }
    }

    /// Names a speaker of a file's transcript (`TranscriptWord.speaker` is an index into its names).
    func renameSpeaker(mediaID: UUID, speaker: Int, to name: String) {
        guard var t = transcripts.transcript(mediaID), speaker >= 0, speaker < 64 else { return }
        while t.speakers.count <= speaker { t.speakers.append("Speaker \(t.speakers.count + 1)") }
        t.speakers[speaker] = name
        do { try transcripts.save(t) }
        catch { message = error.localizedDescription }
    }

    /// Says who speaks a run of words in a file's transcript (indices into its `Transcript.words`; nil: not
    /// known), as Premiere's speaker labels: captions made from the transcript then take that speaker's look. Not
    /// an undo step. A new speaker index gets a name ("Speaker 2") to rename later.
    @discardableResult
    func assignTranscriptSpeaker(mediaID: UUID, words: ClosedRange<Int>, speaker: Int?,
                                 name: String? = nil) -> Bool {
        guard let file = transcripts.transcript(mediaID), words.lowerBound >= 0,
              words.upperBound < file.words.count else { return speakerSelectionChanged() }
        return labelSpeaker([mediaID: Set(words)], speaker: speaker, name: name,
                            naming: name == nil ? [] : [mediaID])
    }

    /// The same source word can appear in several timeline clips. Apply it only once,
    /// together with any names required by the selected files.
    @discardableResult
    func assignTimelineSpeaker(_ selection: ClosedRange<Int>, speaker: Int?,
                               name: String? = nil, naming: Set<UUID> = []) -> Bool {
        let words = timelineTranscript
        guard selection.lowerBound >= 0, selection.upperBound < words.count else { return speakerSelectionChanged() }
        var byMedia: [UUID: Set<Int>] = [:]
        for word in words[selection] { byMedia[word.mediaID, default: []].insert(word.index) }
        return labelSpeaker(byMedia, speaker: speaker, name: name, naming: naming)
    }

    private struct SpeakerSelectionError: LocalizedError {
        var errorDescription: String? { "Check the selected words and speaker, then try again." }
    }

    private func speakerSelectionChanged() -> Bool {
        message = SpeakerSelectionError().errorDescription
        return false
    }

    /// The panel already resolved all timeline appearances. Validate its
    /// frozen selection before and after the worker stages the changed files.
    @MainActor
    func assignReviewedSpeaker(_ byMedia: [UUID: Set<Int>], speaker: Int?, name: String?,
                               naming: Set<UUID>, stillCurrent: @MainActor () -> Bool) async throws {
        guard stillCurrent() else { throw CancellationError() }
        guard let changes = speakerChanges(byMedia, speaker: speaker, name: name, naming: naming)
        else { throw SpeakerSelectionError() }
        try await transcripts.saveReviewed(changes, edited: byMedia, stillCurrent: stillCurrent)
    }

    private func speakerChanges(_ byMedia: [UUID: Set<Int>], speaker: Int?,
                                name: String?, naming: Set<UUID>) -> [UUID: Transcript]? {
        if let speaker, !(0..<64).contains(speaker) { return nil }
        let clean = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !byMedia.isEmpty, naming.isSubset(of: byMedia.keys),
              naming.isEmpty || (speaker != nil && !clean.isEmpty) else { return nil }
        var changes: [UUID: Transcript] = [:]
        for (id, indices) in byMedia {
            guard var file = transcripts.transcript(id), !indices.isEmpty,
                  indices.allSatisfy({ file.words.indices.contains($0) }) else { return nil }
            if let speaker {
                while file.speakers.count <= speaker { file.speakers.append("Speaker \(file.speakers.count + 1)") }
                if naming.contains(id) { file.speakers[speaker] = clean }
            }
            for index in indices {
                file.words[index].speaker = speaker
                file.words[index].speakerCleared = speaker == nil ? true : nil
            }
            changes[id] = file
        }
        return changes
    }

    private func labelSpeaker(_ byMedia: [UUID: Set<Int>], speaker: Int?,
                              name: String?, naming: Set<UUID>) -> Bool {
        guard let changes = speakerChanges(byMedia, speaker: speaker, name: name, naming: naming)
        else { return speakerSelectionChanged() }
        do {
            // The batch checks every original before installing any replacement and
            // publishes once. A stale recording must not leave the others relabelled.
            try transcripts.saveDetected(changes, editedSpeakers: byMedia)
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    // MARK: Editing from the text

    /// Marks in and out around a run of words (one undo step, "Mark words"), as selecting text in Premiere's Text
    /// panel does, so lift, extract and export of in to out work on it.
    func markTranscriptRange(_ selection: ClosedRange<Int>) {
        guard let range = project.timelineRange(of: timelineTranscript, selection) else { return }
        edit("Mark words") { p in
            p.setInPoint(range.start)
            p.setOutPoint(range.end)
        }
    }

    /// Deletes a run of words: the timeline there is cut out on every unlocked track (and the tracks of clips
    /// linked to it) and what follows moves up (one undo step, "Delete words"). The playhead stays on the same
    /// moment. False, with `message`, when a locked track stops it.
    @discardableResult
    func deleteTranscriptRange(_ selection: ClosedRange<Int>, tracks: [UUID]? = nil) -> Bool {
        deleteTranscriptRanges([selection], tracks: tracks)
    }

    /// The same for several runs at once (one undo step).
    @discardableResult
    func deleteTranscriptRanges(_ selections: [ClosedRange<Int>], tracks: [UUID]? = nil) -> Bool {
        let words = timelineTranscript
        let ranges = selections.compactMap { project.timelineRange(of: words, $0) }
        return cutTimeline(ranges, name: "Delete words", ripple: true, tracks: tracks)
    }

    /// The same snapshot must still be on screen. Never retarget old search indices after another edit.
    func removeReviewedWords(_ preview: TranscriptRemoval, selected: Set<Int>, ripple: Bool) -> Bool {
        guard isOpen, !isDragging, !transcriptProgress.isRunning, !selected.isEmpty,
              preview.isCurrent(project: project, path: timelinePath, files: transcripts.all) else {
            message = "The timeline or transcript changed. Review the matches again."
            return false
        }
        let matches = preview.matches()
        let chosen = matches.filter { selected.contains($0.id) }
        let unlocked = Set(project.tracks.filter { !$0.locked }.map(\.id))
        guard chosen.count == selected.count,
              chosen.allSatisfy({ match in
                  preview.words[match.run].allSatisfy { unlocked.contains($0.trackID) }
              }) else {
            message = "Check that the spoken clips are on unlocked tracks."
            return false
        }
        do {
            try transcripts.checkCurrent(Set(chosen.flatMap { preview.words[$0.run].map(\.mediaID) }))
        } catch {
            message = error.localizedDescription
            return false
        }
        let cuts = preview.cuts(matches, selected: selected)
        guard !matches.contains(where: { match in
            !selected.contains(match.id) && cuts.contains(where: { $0.overlaps(match.span) })
        }) else {
            message = "A selected cut overlaps an unchecked match. Review both before cutting."
            return false
        }
        return cutTimeline(cuts, name: ripple ? "Delete words" : "Lift words", ripple: ripple, tracks: nil)
    }

    /// Lifts a run of words: the timeline there is cleared and a gap is left (one undo step, "Lift words").
    @discardableResult
    func liftTranscriptRange(_ selection: ClosedRange<Int>, tracks: [UUID]? = nil) -> Bool {
        guard let range = project.timelineRange(of: timelineTranscript, selection) else { return false }
        return cutTimeline([range], name: "Lift words", ripple: false, tracks: tracks)
    }

    /// Puts words chosen in a media file's transcript (indices into its `Transcript.words`) on the timeline as an
    /// insert (or overwrite): at the timeline's in mark, else at `time`, else at the playhead, on the default
    /// source tracks (`defaultSourceTargets`). One undo step ("Insert words"); the new clip is selected and the
    /// playhead goes to its end.
    @discardableResult
    func insertSourceWords(_ wordRange: ClosedRange<Int>, of mediaID: UUID, at time: Time? = nil,
                           mode: SourceEditMode = .insert) -> Bool {
        guard let transcript = transcripts.transcript(mediaID), let item = project.mediaItem(mediaID),
              let range = transcript.sourceRange(words: wordRange, frameRate: project.settings.frameRate,
                                                 mediaLength: item.duration) else { return false }
        let targets = defaultSourceTargets(for: mediaID)
        let playhead = time ?? player.time
        var placed: [Clip] = []
        let done = proEdit(mode == .insert ? "Insert words" : "Overwrite words") { p in
            _ = p.matchFirstVideo(item)
            placed = try p.insertSourceRange(media: mediaID, range: range, mode: mode, at: playhead,
                                             videoTrack: targets.video, audioTrack: targets.audio)
        }
        if done, let first = placed.first {
            selection = first.id
            player.seek(to: first.end)
        }
        return done
    }

    // MARK: Fillers and pauses

    /// What "remove fillers and pauses" would cut, for a preview the user can untick: filler words of the
    /// settings' language, and pauses at least `minPause` long between words, only where the sound is also quiet
    /// (from the waveforms; a file whose waveform can't be read is judged by its words alone).
    @MainActor
    func fillerPreview(settings: FillerSettings) async -> [TranscriptCut] {
        let words = timelineTranscript
        var quietByMedia: [UUID: [TimeRange]] = [:]
        let ids = Set(project.transcribedClips().map { $0.clip.mediaID })
        for id in ids {
            guard let item = project.mediaItem(id) else { continue }
            if let wave = await waveform(of: item) {
                quietByMedia[id] = wave.quietStretches(below: settings.quietLevel, minLength: settings.minPause)
            } else {
                quietByMedia[id] = [TimeRange(start: .zero, duration: max(item.duration, project.duration))]
            }
        }
        return project.findFillers(in: words, settings: settings, quiet: ids.isEmpty ? nil : project.quietTimeline(quietByMedia))
    }

    /// Cuts out what a preview found (all of it, or the ones left ticked) and closes the gaps: one undo step
    /// ("Remove fillers"). Use the preview right away: after another edit its times are stale.
    @discardableResult
    func removeFillers(_ cuts: [TranscriptCut]) -> Bool {
        cutTimeline(cuts.map(\.range), name: "Remove fillers", ripple: true, tracks: nil)
    }

    /// Finds and removes fillers and pauses in one go (one undo step). False when there were none.
    @MainActor
    @discardableResult
    func removeFillers(settings: FillerSettings) async -> Bool {
        let cuts = await fillerPreview(settings: settings)
        guard !cuts.isEmpty else { return false }
        while isDragging { try? await Task.sleep(nanoseconds: 100_000_000) }
        return removeFillers(cuts)
    }

    // MARK: Search

    /// Where a word or phrase is said on the timeline (case, accents and punctuation ignored).
    func searchTranscript(_ query: String) -> [TimeRange] {
        project.searchTranscript(query, in: timelineTranscript)
    }

    /// The same as runs of `timelineTranscript` indices, for highlighting them in the text.
    func transcriptMatches(_ query: String) -> [ClosedRange<Int>] {
        TranscriptSearch.matches(query, in: timelineTranscript.map(\.text))
    }

    // MARK: Helpers

    private func cutTimeline(_ ranges: [TimeRange], name: String, ripple: Bool, tracks: [UUID]?) -> Bool {
        guard !ranges.isEmpty else { return false }
        let playhead = player.time
        var removed: [TimeRange] = []
        let done = proEdit(name) { p in
            removed = try ripple ? p.extract(ranges: ranges, tracks: tracks) : p.lift(ranges: ranges, tracks: tracks)
        }
        if done, ripple { player.seek(to: Project.timeAfterCuts(playhead, removed)) }
        return done
    }

    @MainActor
    private func waveform(of item: MediaItem) async -> Waveform? {
        await withCheckedContinuation { (done: CheckedContinuation<Waveform?, Never>) in
            if let ready = waveforms.waveform(for: item, completion: { done.resume(returning: $0) }) {
                done.resume(returning: ready)
            }
        }
    }
}
