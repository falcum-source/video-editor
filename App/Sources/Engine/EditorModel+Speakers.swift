import AVFoundation
import EditorCore

extension EditorModel {
    var supportsSpeakerDetection: Bool { true }

    @MainActor
    func canSplitStereo(_ item: MediaItem, streams: Set<Int>) -> Bool {
        guard let current = project.mediaItem(item.id), current.fileName == item.fileName,
              current.audioStreams == item.audioStreams,
              let entry = library.reviewedAudio(item, streams: Array(streams)) else { return false }
        return SplitStereo.stream(item, streams: streams, trackIDs: entry.streams.map { Int($0.trackID) }) != nil
    }

    @MainActor
    private func speakerSelection(_ snapshot: Project, files: [UUID: Transcript]) async throws -> SpeakerSelection {
        let job = Task.detached(priority: .userInitiated) {
            try SpeakerSelection(project: snapshot, files: files)
        }
        transcriptProgress.attach(job)
        return try await withTaskCancellationHandler {
            try await job.value
        } onCancel: { job.cancel() }
    }

    /// Keep every intermediate transcript private until all the files are done. Cancelling must not leave
    /// half a timeline labelled or replace any corrections made during the scan.
    @MainActor
    func detectTimelineSpeakers(locale: Locale, microphones: [UUID: Set<Int>] = [:],
                                splitStereo: Set<UUID> = [], gameDialogue: Bool = false) async -> Bool {
        let progress = transcriptProgress
        guard progress.begin() else { return false }
        defer { progress.end() }
        guard !Task.isCancelled, !isGone else { return false }
        let requested = project
        let recordings = Set(requested.transcribedClips().map { $0.clip.mediaID })
        if requested.media.contains(where: { $0.kind == .sequence && recordings.contains($0.id) }) {
            let route = gameDialogue ? "Full mix" : "Timeline audio"
            message = "Open the nested sequence to detect speakers there, or choose \(route) to listen to this timeline."
            return false
        }
        let revisions: [UUID: MediaFileIdentity] = Dictionary(uniqueKeysWithValues: recordings.compactMap { id in
            guard let revision = library.entry(id)?.fileIdentity else { return nil }
            return (id, revision)
        })
        // The switch refers to the track the user reviewed, including when
        // the route came from a saved transcript instead of the picker.
        let reviewed = Dictionary(uniqueKeysWithValues: splitStereo.map { id in
            (id, (asset: library.entry(id)?.asset, route: transcripts.sourceStreams(id),
                  transcribed: transcripts.all[id] != nil))
        })
        await open()
        guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
        await fillAudioStreams(for: requested.media.filter { recordings.contains($0.id) })
        guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
        let original = transcripts.all, snapshot = project
        let inferredSpeakerWords = transcripts.inferredSpeakerWords
        let report = progress.reporter()
        let missing = snapshot.untranscribedMedia(original)
        var working = original
        do {
            guard snapshot.tracks == requested.tracks,
                  recordings.allSatisfy({ snapshot.mediaItem($0)?.fileName == requested.mediaItem($0)?.fileName }) else {
                throw SpeakerMicrophones.Failure.changed
            }
            guard Set(microphones.keys).isSubset(of: Set(missing)) else {
                if microphones.keys.contains(where: { original[$0] != nil }) { throw SpeakerMicrophones.Failure.savedTranscript }
                throw SpeakerMicrophones.Failure.changed
            }
            // A chosen index was reviewed against these specific track IDs.
            // Opening may fill legacy metadata for Automatic, never remap a pick.
            guard microphones.keys.allSatisfy({ requested.mediaItem($0)?.audioStreams == snapshot.mediaItem($0)?.audioStreams }) else {
                throw SpeakerMicrophones.Failure.changed
            }
            // Freeze the same tracks for recognition and speaker measurement. A relink or
            // another window changing a transcript must never redirect a scan in progress.
            // A word spanning several short cuts can belong to no single clip. Use the
            // caption mapping for both source validation and measurement.
            let saved = Dictionary(uniqueKeysWithValues: recordings.compactMap { id in
                transcripts.sourceStreams(id).map { (id, $0) }
            })
            let prior = try await speakerSelection(snapshot, files: original)
            guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
            let recorded = Set(missing).union(prior.ids)
            guard splitStereo.isSubset(of: recorded), CaptionInputs.match(project, snapshot),
                  transcripts.all == original, transcripts.inferredSpeakerWords == inferredSpeakerWords,
                  recorded.allSatisfy({ transcripts.sourceStreams($0) == saved[$0] })
            else { throw SpeakerMicrophones.Failure.changed }
            var sources: [UUID: (entry: MediaLibrary.Loaded, streams: [Int])] = [:]
            let scanShare = gameDialogue && !missing.isEmpty ? 0.08 : 0.0
            for (position, id) in recorded.enumerated() {
                guard let item = snapshot.mediaItem(id), let entry = library.entry(id),
                      entry.asset.url.standardizedFileURL == library.url(item).standardizedFileURL else {
                    throw TimelineTranscriber.Failure.noSound
                }
                guard let identity = entry.fileIdentity, revisions[id] == nil || revisions[id] == identity else {
                    throw SpeakerMicrophones.Failure.changed
                }
                var streams = try SpeakerMicrophones.resolve(item, trackIDs: entry.streams.map { Int($0.trackID) },
                                                            selection: microphones[id], hasTranscript: original[id] != nil,
                                                            saved: saved[id])
                if gameDialogue, original[id] == nil, microphones[id] == nil,
                   !splitStereo.contains(id), item.audioStreamCount > 1 {
                    let preferred = streams
                    let scan = Task.detached(priority: .userInitiated) {
                        try await GameDialogueSpeech.activeStreams(entry, item: item, preferred: preferred) {
                            report(scanShare * (Double(position) + $0) / Double(recorded.count))
                        }
                    }
                    progress.attach(scan)
                    streams = try await withTaskCancellationHandler {
                        try await scan.value
                    } onCancel: { scan.cancel() }
                    guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
                }
                if splitStereo.contains(id) {
                    guard let choice = reviewed[id], choice.asset === entry.asset,
                          choice.route == saved[id], choice.transcribed == (original[id] != nil),
                          requested.mediaItem(id)?.audioStreams == item.audioStreams,
                          let index = SplitStereo.stream(item, streams: Set(streams),
                                                         trackIDs: entry.streams.map { Int($0.trackID) }),
                          let track = entry.audio(stream: index), let metadata = item.audioStream(index)
                    else { throw SpeakerMicrophones.Failure.changed }
                    try await SplitStereo.verify(track, expectedID: metadata.trackID)
                    guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
                }
                sources[id] = (entry, streams)
            }
            // A complete Automatic scan may already have proven silence. Do
            // not request permission or read that recording a second time.
            let listening = missing.filter { sources[$0]?.streams.isEmpty != true }
            guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
            if !missing.isEmpty, listening.isEmpty, savedWords.isEmpty {
                throw TimelineTranscriber.Failure.silent
            }
            if !listening.isEmpty, !(await TimelineTranscriber.requestPermission()) {
                throw TimelineTranscriber.Failure.notAllowed
            }
            var firstMiss: (UUID, Time)?
            for (i, id) in listening.enumerated() {
                guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
                guard let source = sources[id], !source.streams.isEmpty,
                      let current = library.entry(id), current.asset === source.entry.asset,
                      current.streams.map(\.trackID) == source.entry.streams.map(\.trackID),
                      project.mediaItem(id)?.fileName == snapshot.mediaItem(id)?.fileName else {
                    throw SpeakerMicrophones.Failure.changed
                }
                let job = Task {
                    try await source.entry.requireCurrentSpeechSource()
                    return try await MediaTranscriber.listen(source.entry, locale: locale, streams: source.streams,
                                                             onDeviceOnly: true, gameDialogue: gameDialogue) {
                        report(scanShare + (0.6 - scanShare) * (Double(i) + $0) / Double(listening.count))
                    }
                }
                progress.attach(job)
                do {
                    let outcome = try await withTaskCancellationHandler {
                        try await job.value
                    } onCancel: { job.cancel() }
                    working[id] = Self.transcriptForSpeakerDetection(mediaID: id, locale: outcome.locale, heard: outcome.words)
                    if firstMiss == nil, let gap = outcome.firstPossibleGap,
                       snapshot.transcribedClips().contains(where: {
                           $0.clip.mediaID == id && $0.clip.sourceRange.contains(gap)
                       }) { firstMiss = (id, gap) }
                } catch TimelineTranscriber.Failure.silent {
                    continue
                } catch TimelineTranscriber.Failure.speechNotRecognized {
                    continue
                }
            }
            let start = missing.isEmpty ? 0.0 : 0.6
            let timeline = missing.isEmpty ? prior : try await speakerSelection(snapshot, files: working)
            guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
            let ids = timeline.ids
            var observations: [(reading: SpeakerReading, speaker: Int?)] = []
            var positions: [(id: UUID, start: Int, indices: [Int])] = []
            var routes: [UUID: (tracks: [MediaAudioStream], identity: MediaFileIdentity)] = [:]
            for (i, id) in ids.enumerated() {
                guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
                guard let source = sources[id], let item = snapshot.mediaItem(id), let t = working[id] else {
                    throw TimelineTranscriber.Failure.noSound
                }
                let indices = timeline.indices[id] ?? []
                let job = Task.detached(priority: .userInitiated) {
                    try await source.entry.requireCurrentSpeechSource()
                    return try await Self.readSpeakers(source.entry, item: item, streams: source.streams,
                                                splitStereo: splitStereo.contains(id), transcript: t, indices: indices) {
                        report(start + (1 - start) * (Double(i) + $0) / Double(ids.count))
                    }
                }
                progress.attach(job)
                let readings = try await withTaskCancellationHandler {
                    try await job.value
                } onCancel: { job.cancel() }
                if let identity = source.entry.fileIdentity, readings.values.contains(where: { $0.microphone != nil }),
                   let route = await Self.namingRoute(item, source.entry, streams: source.streams,
                                                     split: splitStereo.contains(id)),
                   await MediaFileIdentity.read(source.entry.asset.url) == identity {
                    routes[id] = (route, identity)
                }
                let first = observations.count
                var measured: [Int] = []
                for index in indices {
                    guard var reading = readings[index] else { continue }
                    reading.sourceID = id
                    measured.append(index)
                    observations.append((reading, t.words[index].speaker))
                }
                positions.append((id, first, measured))
            }
            guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
            // Group immutable snapshots and edit each transcript once, away from the editor.
            let grouping = Task.detached(priority: .userInitiated) { [working, observations, positions, routes] in
                try Task.checkCancellation()
                let observed = Set(observations.compactMap(\.speaker))
                let reserved = Self.reservedSpeakerIDs(in: working, observed: observed)
                var inferred = Set<Int>()
                for position in positions {
                    guard let guesses = inferredSpeakerWords[position.id] else { continue }
                    for (offset, index) in position.indices.enumerated() where guesses.contains(index) {
                        inferred.insert(position.start + offset)
                    }
                }
                let labels = SpeakerReading.labels(observations, reserved: reserved, inferred: inferred)
                try Task.checkCancellation()
                var hasSpeaker = timeline.hasSpeaker
                var offers: [UUID: [Int: IsolatedSpeaker]] = [:]
                var changes = working.filter { original[$0.key] == nil }
                for (id, start, indices) in positions {
                    try Task.checkCancellation()
                    guard var file = working[id] else { continue }
                    var changed = false
                    for (offset, index) in indices.enumerated() {
                        guard let label = labels[start + offset], file.words[index].speaker == nil else { continue }
                        file.words[index].speaker = label
                        while file.speakers.count <= label {
                            file.speakers.append("Speaker \(file.speakers.count + 1)")
                        }
                        changed = true
                    }
                    guard changed else { continue }
                    changes[id] = file
                    hasSpeaker = true
                    if let route = routes[id], let before = working[id] {
                        var microphones: [Int: Int] = [:]
                        for (offset, index) in indices.enumerated() {
                            microphones[index] = observations[start + offset].reading.microphone?.stream
                        }
                        offers[id] = IsolatedSpeaker.offers(before: before, after: file, microphones: microphones,
                                                           route: route.tracks, split: splitStereo.contains(id),
                                                           identity: route.identity)
                    }
                }
                return (changes: changes, hasSpeaker: hasSpeaker, offers: offers)
            }
            progress.attach(grouping)
            let result = try await withTaskCancellationHandler {
                try await grouping.value
            } onCancel: { grouping.cancel() }
            guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
            // Revalidate even silent tracks and unchanged anchors. Their labels
            // and microphone assignments helped resolve the other recordings.
            for source in sources.values {
                guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
                try await source.entry.requireCurrentSpeechSource()
            }
            guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
            guard CaptionInputs.match(project, snapshot), transcripts.all == original,
                  transcripts.inferredSpeakerWords == inferredSpeakerWords,
                  recorded.allSatisfy({ id in
                      guard let entry = library.entry(id), let source = sources[id] else { return false }
                      return transcripts.sourceStreams(id) == saved[id] && entry.asset === source.entry.asset
                          && entry.streams.map(\.trackID) == source.entry.streams.map(\.trackID)
                  }) else {
                message = "The timeline or transcript changed. Try detecting speakers again."
                return false
            }
            if let notice = try Self.publishSpeakerDetection(result.changes, hasSpeaker: result.hasSpeaker,
                                                             timelineMedia: Set(ids),
                                                             inputs: Set(original.keys).union(missing),
                                                             streams: sources.mapValues { $0.streams },
                                                             chosen: Set(microphones.keys), to: transcripts) {
                // Anonymous words are still usable for the preset. Do not turn
                // an empty timeline, failed scan or cancellation into success.
                if !gameDialogue || ids.isEmpty {
                    message = notice
                    return false
                }
            }
            transcripts.isolatedSpeakers = result.offers.filter { id, offers in
                !offers.isEmpty && transcripts.sourceStreams(id) == sources[id]?.streams
            }
            if let (id, time) = firstMiss, let item = snapshot.mediaItem(id) {
                message = "Check \(item.name) near \(snapshot.settings.frameRate.timecode(time)) for possible missed speech."
            }
            return true
        } catch {
            if !progress.isCancelled && !Task.isCancelled { message = error.localizedDescription }
            return false
        }
    }

    /// A route suitable for detection might be a downmix or have legacy
    /// track IDs. Only advertise actual mono tracks or verified stereo sides.
    private static func namingRoute(_ item: MediaItem, _ entry: MediaLibrary.Loaded, streams: [Int],
                                    split: Bool) async -> [MediaAudioStream]? {
        let route = streams.compactMap { item.audioStream($0) }
        guard route.map(\.index) == streams, IsolatedSpeaker.inputs(route, split: split) != nil else { return nil }
        for stream in route {
            guard !Task.isCancelled, let track = entry.audio(stream: stream.index),
                  Int(track.trackID) == stream.trackID,
                  let formats = try? await track.load(.formatDescriptions), !formats.isEmpty,
                  formats.allSatisfy({
                      CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mChannelsPerFrame == UInt32(stream.channels)
                  }) else { return nil }
            let name = await MediaLibrary.trackName(track)
            guard SpeakerCapture.individualMic(channels: 1, name: name) else { return nil }
        }
        return route
    }

    @MainActor
    func nameIsolatedSpeaker(_ offer: IsolatedSpeaker, name: String, stillCurrent: () -> Bool) async throws {
        let streams = offer.route.map(\.index)
        guard let item = project.mediaItem(offer.mediaID), let entry = library.reviewedAudio(item, streams: streams),
              entry.fileIdentity == offer.identity, await MediaFileIdentity.read(entry.asset.url) == offer.identity,
              !Task.isCancelled, stillCurrent(), project.mediaItem(offer.mediaID) == item,
              library.entry(item.id)?.asset === entry.asset,
              streams.compactMap({ item.audioStream($0) }) == offer.route else { throw SpeakerMicrophones.Failure.changed }
        try transcripts.nameIsolatedSpeaker(offer, name: name)
    }

    /// A complete recognition pass can be useful even when no speaker was identifiable.
    /// Keep only newly heard timeline sources in that case. No labels means no automatic
    /// caption creation, so the editor can review the words and label them manually first.
    static func publishSpeakerDetection(_ changes: [UUID: Transcript], hasSpeaker: Bool,
                                        timelineMedia: Set<UUID>, inputs: Set<UUID>,
                                        streams: [UUID: [Int]] = [:], chosen: Set<UUID> = [],
                                        to store: TranscriptStore) throws -> String? {
        try Task.checkCancellation()
        guard !timelineMedia.isEmpty else { return "No speech was found in the current timeline edit." }
        let updates = hasSpeaker ? changes : changes.filter {
            timelineMedia.contains($0.key) && store.all[$0.key] == nil && !$0.value.words.isEmpty
        }
        // Unchanged files may have anchored voices. Reject edits from another window
        // before installing the batch. saveDetected checks the replacements themselves.
        try store.checkCurrent(inputs.subtracting(updates.keys))
        try Task.checkCancellation()
        if !updates.isEmpty {
            // Preserve existing provenance as well as manual corrections. A legacy transcript
            // measured with Automatic does not become proof that those tracks were transcribed.
            let fresh = streams.filter { updates[$0.key] != nil && store.all[$0.key] == nil }
            try store.saveDetected(updates, streams: fresh, chosen: chosen, inferred: true)
        }
        guard !hasSpeaker else { return nil }
        return "Couldn’t distinguish voices reliably. The words are saved. Assign speakers in Layout → Transcript → Speakers."
    }

    // An empty result must leave the source available for a later transcription attempt.
    static func transcriptForSpeakerDetection(mediaID: UUID, locale: Locale, heard: [TranscribedWord]) -> Transcript? {
        let transcript = Transcript(mediaID: mediaID, locale: locale.identifier, heard: heard)
        return transcript.words.isEmpty ? nil : transcript
    }

    static func reservedSpeakerIDs(in files: [UUID: Transcript], observed: Set<Int>) -> Set<Int> {
        var reserved = Set<Int>()
        var previousFiles = Set<Int>()
        for file in files.values {
            for (id, raw) in file.speakers.prefix(64).enumerated() {
                let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty, name != "Speaker \(id + 1)" { reserved.insert(id) }
            }
            // A shared number is ambiguous even if only one of its recordings
            // has a measurable word in this edit. Preserve both manual assignments.
            var assigned = Set<Int>()
            for word in file.words {
                if let id = word.speaker { assigned.insert(id) }
            }
            reserved.formUnion(assigned.subtracting(observed))
            reserved.formUnion(assigned.intersection(previousFiles))
            previousFiles.formUnion(assigned)
        }
        return reserved
    }

    /// AVAssetReader's sample-rate converter may stop short of a word at
    /// the end of a track. Read at most 250 ms without rate conversion. A
    /// missing packet, a shifted clock or a shortened track is still a veto.
    static func recoverSpeakerTail(asset: AVAsset, track: AVAssetTrack, range: TimeRange,
                                   pcm: inout [Float], decoded: inout IndexSet) throws {
        try Task.checkCancellation()
        guard let frames = SpeakerReadWindow.exactFrames(duration: range.duration, capacity: pcm.count),
              SpeakerReadWindow.missingTail(frames: frames, decoded: decoded) != nil,
              let reader = try? AVAssetReader(asset: asset) else { return }
        let start = max(range.start, range.end - Time(seconds: 0.25))
        reader.timeRange = TimeRange(start: start, end: range.end).cm
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return }
        reader.add(output)
        guard reader.startReading() else { return }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var native = [Float](), block = [Float]()
        var rate = 0
        while let buffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let stamp = CMSampleBufferGetPresentationTimeStamp(buffer)
            guard stamp.isNumeric, let format = CMSampleBufferGetFormatDescription(buffer),
                  let audio = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  audio.mChannelsPerFrame == 1, audio.mBytesPerFrame == 4,
                  let hz = Int(exactly: audio.mSampleRate), (8_000...48_000).contains(hz),
                  rate == 0 || rate == hz,
                  SpeakerReadWindow.packetStarts(at: Time(stamp) - start, frame: native.count, rate: hz),
                  SampleBufferPCM.floats(buffer, into: &block), block.count == CMSampleBufferGetNumSamples(buffer),
                  block.count <= hz / 4 - native.count else { return }
            rate = hz
            native.append(contentsOf: block)
        }
        try Task.checkCancellation()
        guard reader.status == .completed else { return }
        SpeakerReadWindow.recoverTail(native, rate: rate, into: &pcm, decoded: &decoded, frames: frames)
    }

    /// Decode bounded groups of adjacent words. Keep source times, including an audio track's start offset.
    private static func readSpeakers(_ entry: MediaLibrary.Loaded, item: MediaItem, streams: [Int],
                                     splitStereo: Bool, transcript: Transcript, indices: [Int],
                                     report: (Double) -> Void) async throws -> [Int: SpeakerReading] {
        var separate = streams.count > 1
        var result: [Int: SpeakerReading] = [:]
        let words = transcript.words
        let windows = SpeakerReadWindow.plan(words: words, indices: indices, length: entry.length)
        guard !windows.isEmpty else { report(1); return [:] }
        var sources: [(Int, AVAssetTrack, TimeRange)] = []
        for stream in streams {
            try Task.checkCancellation()
            guard let track = entry.audio(stream: stream) else { report(1); return [:] }
            if separate {
                // A saved route can have valid track IDs but no channel counts.
                // Read only missing metadata from the selected source. Changing the
                // project's stream list here could redirect automatic recognition.
                var metadata = item.audioStream(stream)
                if metadata?.channels == 0 {
                    let actual = await MediaLibrary.audioStreams(of: [track]).first
                    metadata?.channels = actual?.channels ?? 0
                    if metadata?.name == nil { metadata?.name = actual?.name }
                }
                separate = SpeakerCapture.individualMic(channels: metadata?.channels ?? 0, name: metadata?.name)
            }
            let source = try await track.load(.timeRange)
            guard source.start.isNumeric, source.duration.isNumeric else { report(1); return [:] }
            sources.append((stream, track, TimeRange(start: Time(source.start), duration: Time(source.duration))))
        }
        for (number, window) in windows.enumerated() {
            try Task.checkCancellation()
            var captures: [Int: SpeakerCapture] = [:]
            var gaps = Set<Int>()
            for (stream, track, source) in sources {
                try Task.checkCancellation()
                let offset = max(window.range.start, source.start)
                let limit = min(window.range.end, source.end)
                guard offset < limit else { continue }
                let range = TimeRange(start: offset, end: limit)
                let stereo = splitStereo ? try SplitStereo.read(asset: entry.asset, track: track, range: range) : nil
                var decoded = IndexSet()
                var pcm = splitStereo ? [] : try readMono(asset: entry.asset, track: track, range: range,
                                                          alignToSource: true, decoded: &decoded)
                if !splitStereo, SpeakerReadWindow.missingTail(frames: pcm.count, decoded: decoded) != nil {
                    try recoverSpeakerTail(asset: entry.asset, track: track, range: range, pcm: &pcm, decoded: &decoded)
                }
                for index in window.indices {
                    try Task.checkCancellation()
                    let word = words[index]
                    // Late starts and early ends can veto a word, never identify it.
                    let start = max(word.start, offset), end = min(word.end, limit)
                    guard start < end else { continue }
                    let a = Int(((start - offset).seconds * LoudnessAnalyzer.sampleRate).rounded())
                    let b = Int(((end - offset).seconds * LoudnessAnalyzer.sampleRate).rounded())
                    guard a < b else { continue }
                    let complete = start == word.start && end == word.end
                    if let stereo {
                        if complete { result[index] = stereo.reading(a..<b, mediaID: item.id) }
                        continue
                    }
                    guard b <= pcm.count, decoded.contains(integersIn: a..<b) else {
                        gaps.insert(index)
                        continue
                    }
                    if sources.count == 1 {
                        if complete { result[index] = SpeakerReading.measure(pcm[a..<b]) }
                    } else {
                        captures[index, default: SpeakerCapture()].add(pcm[a..<b], stream: stream, complete: complete)
                    }
                }
            }
            for (index, capture) in captures where !gaps.contains(index) {
                try Task.checkCancellation()
                result[index] = capture.resolve(mediaID: item.id, microphoneCount: separate ? streams.count : nil)
            }
            try Task.checkCancellation()
            report(Double(number + 1) / Double(windows.count))
        }
        return result
    }
}
