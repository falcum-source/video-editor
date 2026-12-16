import AVFoundation
import EditorCore
import Foundation

extension EditorModel {
    /// Pin the opened files once per review. A replacement in Files can
    /// keep its name, microphone IDs and even its exact byte count.
    @MainActor
    func censorReviewRevisions() -> [UUID: MediaFileIdentity] {
        var revisions: [UUID: MediaFileIdentity] = [:]
        for item in project.media where item.kind == .audio || item.kind == .video {
            revisions[item.id] = library.entry(item.id)?.fileIdentity
        }
        return revisions
    }

    @MainActor
    func autoCensor(_ choices: [String: WordCensor.Sound], cleanup: CaptionCleanup,
                    pitch: Double, level: Double, blur: Bool, custom: [String: UUID],
                    removing: Set<PreviousCensor>, reviewed: Project, reviewedFiles: [UUID: Transcript],
                    sourceStreams: [UUID: [Int]], reviewedRevisions: [UUID: MediaFileIdentity] = [:]) async -> Bool {
        guard !Task.isCancelled, !isGone else { return false }
        let sequence = timelinePath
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
        var pictureIDs = Set<UUID>()
        var targets: [(MouthBlur, String)] = []
        if blur {
            var processed: [UUID: Set<TimeRange>] = [:]
            for hit in hits {
                guard let target = MouthBlur(project: original, word: hit),
                      let picture = original.clip(target.clipID) else {
                    message = "Mouth blur needs one visible linked video covering every word. Skip this word or turn blur off."
                    return false
                }
                if !processed[target.clipID, default: []].insert(target.source).inserted { continue }
                pictureIDs.insert(picture.mediaID)
                targets.append((target, hit.text))
            }
        }
        let ids = pictureIDs.union(routes.keys)
        var expected = reviewedRevisions
        for id in ids where expected[id] == nil { expected[id] = library.entry(id)?.fileIdentity }
        if ids.contains(where: { library.entry($0) == nil }) { await open() }
        func checkedSources() -> [UUID: MediaLibrary.Loaded]? {
            var sources: [UUID: MediaLibrary.Loaded] = [:]
            for (id, indices) in routes {
                guard let item = original.mediaItem(id),
                      let entry = library.reviewedAudio(item, streams: Array(indices)) else { return nil }
                sources[id] = entry
            }
            for id in pictureIDs where sources[id] == nil {
                guard let item = original.mediaItem(id), let entry = library.entry(id),
                      entry.asset.url.standardizedFileURL == library.url(item).standardizedFileURL else { return nil }
                sources[id] = entry
            }
            return sources
        }
        guard !Task.isCancelled else { return false }
        guard let sources = checkedSources(), original == project else {
            message = SpeakerMicrophones.Failure.changed.errorDescription
            return false
        }
        // A scan checks one recording as it finishes. Recheck the whole
        // batch before publishing, including a separate camera, replacement
        // sound or earlier word that could change while another was scanned.
        func verifyBatch() async -> Bool {
            let changed = "A recording changed. Reopen the project and check the transcript before applying Auto censor."
            do {
                for (id, entry) in sources {
                    guard expected[id] == nil || expected[id] == entry.fileIdentity else {
                        message = changed
                        return false
                    }
                    try await entry.requireCurrentSpeechSource()
                }
            } catch {
                if !Task.isCancelled { message = changed }
                return false
            }
            guard !Task.isCancelled, !isGone else { return false }
            guard !isDragging, sequence == timelinePath, original == project, files == transcripts.all,
                  sourceStreams == transcripts.confirmedMicrophones, let current = checkedSources(),
                  sources.allSatisfy({ current[$0.key]?.asset === $0.value.asset &&
                                      current[$0.key]?.fileIdentity == $0.value.fileIdentity }) else {
                message = "The recording, transcript or timeline changed. Review these words again."
                return false
            }
            return true
        }
        var pcm: [String: [Int: Data]] = [:]
        let needsPCM = choices.values.contains(.custom) || choices.values.contains(.reverse)
        if needsPCM || !targets.isEmpty {
            guard await verifyBatch() else { return false }
        }
        if needsPCM {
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
        var masks: [(MouthBlur, TrackedPath)] = []
        for (target, text) in targets {
            if Task.isCancelled { return false }
            guard let result = await analyse(.faces, clipID: target.clipID, work: { reader, report in
                try VisionAnalysis.mouth(reader, target: target, progress: report)
            }) else { return false }
            guard let path = result else {
                message = "Couldn’t track one clear mouth throughout “\(text)”. Skip this word or turn blur off."
                return false
            }
            let tracked = stabilized(path, in: target.clipID)
            guard tracked.samples.count == path.samples.count else {
                message = "Couldn’t position the mouth blur on the stabilised picture."
                return false
            }
            masks.append((target, tracked))
        }
        guard await verifyBatch() else { return false }
        // Another editor window can replace the saved microphone choices without changing the words.
        do {
            try transcripts.checkCurrent(Set(original.transcribedClips().map { $0.clip.mediaID }))
        } catch {
            message = error.localizedDescription
            return false
        }
        guard !Task.isCancelled else { return false }
        var conflict = false
        var scans = mouthMasks
        let previous = rootProject
        let done = proEdit("Auto censor") { p in
            do {
                try p.autoCensor(files, choices: choices, cleanup: cleanup, pitch: pitch, level: level,
                                 replacements: pcm, removing: removing, sourceStreams: sourceStreams)
            } catch EditError.noRoom {
                conflict = true
                throw EditError.noRoom
            }
            for (target, path) in masks {
                let id = try target.apply(path, to: &p)
                if let picture = p.clip(target.clipID), let source = sources[picture.mediaID],
                   let revision = source.fileIdentity {
                    scans.remember(id, target: target, path: path, clip: picture, url: source.asset.url, revision: revision)
                }
            }
            CensorReview.syncCaptionNames(from: original, to: &p)
        }
        if done {
            mouthMasks = scans
            rememberRecordingChecks(previous: previous, audio: Set(hits.map(\.mediaID)), pictures: pictureIDs)
        }
        if conflict {
            message = "Some words overlap. Skip one or select the previous audio edit to remove."
        }
        return done
    }
}
