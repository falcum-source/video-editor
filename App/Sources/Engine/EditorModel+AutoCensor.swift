import EditorCore
import Foundation

extension EditorModel {
    @MainActor
    func autoCensor(_ choices: [String: WordCensor.Sound], cleanup: CaptionCleanup,
                    pitch: Double, level: Double, blur: Bool, custom: [String: UUID],
                    removing: Set<PreviousCensor>, reviewed: Project, reviewedFiles: [UUID: Transcript],
                    sourceStreams: [UUID: [Int]]) async -> Bool {
        let files = transcripts.all
        let original = project
        guard files == reviewedFiles, original == reviewed, transcripts.confirmedMicrophones == sourceStreams else {
            message = "The transcript, microphones or timeline changed. Review these words again."
            return false
        }
        let hits = original.censorHits(files, cleanup: cleanup, sourceStreams: sourceStreams)
            .filter { choices[$0.id] != nil }
        // Validate even a plain bleep or mute. A changed stream order could
        // otherwise leave the intended voice audible and silence another one.
        var routes: [UUID: Set<Int>] = [:]
        for hit in hits {
            guard let clip = original.clip(hit.clipID) else { return false }
            let streams = sourceStreams[hit.mediaID] ?? original.censorStreams(clip)
            routes[hit.mediaID, default: []].formUnion(streams)
            if choices[hit.id] == .custom, let sound = custom[hit.id] {
                routes[sound, default: []].insert(0)
            }
        }
        for edit in removing {
            guard let clip = original.clip(edit.clipID) else { return false }
            routes[clip.mediaID, default: []].insert(edit.stream)
        }
        if routes.keys.contains(where: { library.entry($0) == nil }) { await open() }
        func checkedSources() -> [UUID: MediaLibrary.Loaded]? {
            var sources: [UUID: MediaLibrary.Loaded] = [:]
            for (id, indices) in routes {
                guard let item = original.mediaItem(id),
                      let entry = library.reviewedAudio(item, streams: Array(indices)) else { return nil }
                sources[id] = entry
            }
            return sources
        }
        guard !Task.isCancelled else { return false }
        guard let sources = checkedSources(), original == project else {
            message = SpeakerMicrophones.Failure.changed.errorDescription
            return false
        }
        var pcm: [String: [Int: Data]] = [:]
        if choices.values.contains(.custom) || choices.values.contains(.reverse) {
            let flag = AnalysisCancelFlag()
            let read = Task.detached(priority: .userInitiated) { () -> [String: [Int: Data]]? in
                var rendered: [String: [Int: Data]] = [:]
                for hit in hits {
                    guard let sound = choices[hit.id], sound == .reverse || sound == .custom else { continue }
                    guard let clip = original.clip(hit.clipID), let word = files[hit.mediaID]?.words[hit.index],
                          let id = sound == .custom ? custom[hit.id] : hit.mediaID,
                          let entry = sources[id], !flag.isCancelled else { return nil }
                    // A long segment can exhaust the device when embedded in every project snapshot.
                    let span = sound == .custom
                        ? TimeRange(start: .zero, duration: min(entry.length, hit.range.duration))
                        : TimeRange(start: max(word.start, clip.sourceRange.start), end: min(word.end, clip.sourceRange.end))
                    guard !span.isEmpty, span.duration <= Time(seconds: 30) else { return nil }
                    for stream in original.censorStreams(clip, sourceStreams: sourceStreams) {
                        guard let track = entry.audio(stream: sound == .custom ? 0 : stream),
                              let signal = AnalysisAudioReader.read(entry.asset, track: track, length: span.duration,
                                                                    rate: WordCensor.rate, range: span,
                                                                    cancel: flag, progress: { _ in }),
                              !signal.isEmpty else { return nil }
                        rendered[hit.id, default: [:]][stream] = WordCensor.encode(signal.samples,
                                                                                   reverse: sound == .reverse && !clip.reversed)
                    }
                }
                return rendered
            }
            guard let rendered = await withTaskCancellationHandler(operation: { await read.value },
                                                                   onCancel: { flag.cancel() }) else {
                if !Task.isCancelled { message = "Couldn’t read a replacement. Choose a playable sound or use Bleep." }
                return false
            }
            pcm = rendered
        }
        var masks: [(UUID, TimeRange, TrackedPath)] = []
        if blur {
            var processed: [UUID: Set<TimeRange>] = [:]
            for hit in hits {
                let video = original.linkedClips(of: hit.clipID).first { clip in
                    guard clip.isEnabled, let at = original.locate(clip.id) else { return false }
                    return original.tracks[at.track].kind == .video && original.mediaItem(clip.mediaID)?.kind == .video
                }
                guard let video, video.range.start <= hit.start, video.range.end >= hit.end, !video.freeze else {
                    message = "Mouth blur needs a linked video covering every word. Skip this word or turn blur off."
                    return false
                }
                let a = video.sourceTime(at: hit.start), b = video.sourceTime(at: hit.end)
                let span = TimeRange(start: min(a, b), end: max(a, b))
                guard processed[video.id, default: []].insert(span).inserted else { continue }
                if Task.isCancelled { return false }
                guard let result = await analyse(.faces, clipID: video.id, work: { reader, report in
                    try VisionAnalysis.mouth(reader, range: span, progress: report)
                }) else { return false }
                guard let path = result else {
                    message = "Couldn’t locate one clear mouth for “\(hit.text)”. Skip this word or turn blur off."
                    return false
                }
                masks.append((video.id, span, stabilized(path, in: video.id)))
            }
        }
        guard !Task.isCancelled else { return false }
        guard original == project, files == transcripts.all, sourceStreams == transcripts.confirmedMicrophones,
              checkedSources() != nil else {
            message = "The transcript, microphones or timeline changed. Review these words again."
            return false
        }
        // Another editor window can replace the saved microphone choices without changing the words.
        do {
            try transcripts.checkCurrent(Set(original.transcribedClips().map { $0.clip.mediaID }))
        } catch {
            message = error.localizedDescription
            return false
        }
        guard !Task.isCancelled else { return false }
        var conflict = false
        let done = proEdit("Auto censor") { p in
            do {
                try p.autoCensor(files, choices: choices, cleanup: cleanup, pitch: pitch, level: level,
                                 replacements: pcm, removing: removing, sourceStreams: sourceStreams)
            } catch EditError.noRoom {
                conflict = true
                throw EditError.noRoom
            }
            for (id, span, path) in masks {
                let added = try p.addRedactionMasks(for: [path], to: id, padding: 0.6)
                guard let at = p.locate(id), let mask = added.first,
                      let i = p.tracks[at.track].clips[at.clip].masks.firstIndex(where: { $0.id == mask.id })
                else { throw EditError.noSuchMask }
                var keys: [Keyframe] = []
                if span.start > .zero { keys.append(Keyframe(time: .zero, value: 0, easing: .hold)) }
                keys.append(Keyframe(time: span.start, value: 1, easing: .hold))
                keys.append(Keyframe(time: span.end, value: 0, easing: .hold))
                p.tracks[at.track].clips[at.clip].masks[i].opacity.keyframes = keys
            }
        }
        if conflict {
            message = "Some words overlap. Skip one or select the previous audio edit to remove."
        }
        return done
    }
}
