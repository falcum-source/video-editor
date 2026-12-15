import AVFoundation
import EditorCore

extension EditorModel {
    var supportsSpeakerDetection: Bool { true }

    /// Keep every intermediate transcript private until all the files are done. Cancelling must not leave
    /// half a timeline labelled or replace any corrections made during the scan.
    @MainActor
    func detectTimelineSpeakers(locale: Locale) async -> Bool {
        let progress = transcriptProgress
        guard progress.begin() else { return false }
        defer { progress.end() }
        guard !Task.isCancelled, !isGone else { return false }
        await open()
        guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
        let original = transcripts.all, snapshot = project
        let report = progress.reporter()
        let missing = snapshot.untranscribedMedia(original)
        var working = original
        do {
            if !missing.isEmpty, !(await TimelineTranscriber.requestPermission()) {
                throw TimelineTranscriber.Failure.notAllowed
            }
            for (i, id) in missing.enumerated() {
                guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
                guard let entry = library.entry(id), let item = snapshot.mediaItem(id) else {
                    throw TimelineTranscriber.Failure.noSound
                }
                let voice = item.likelyVoiceStreams
                let job = Task {
                    try await MediaTranscriber.transcribe(entry, locale: locale, streams: voice.isEmpty ? nil : voice,
                                                          onDeviceOnly: true) {
                        report(0.6 * (Double(i) + $0) / Double(missing.count))
                    }
                }
                progress.attach(job)
                do {
                    let heard = try await withTaskCancellationHandler {
                        try await job.value
                    } onCancel: { job.cancel() }
                    working[id] = Self.transcriptForSpeakerDetection(mediaID: id, locale: locale, heard: heard)
                } catch TimelineTranscriber.Failure.silent {
                    continue
                } catch TimelineTranscriber.Failure.speechNotRecognized {
                    continue
                }
            }
            let start = missing.isEmpty ? 0.0 : 0.6
            let timeline = snapshot.timelineWords(working)
            let grouped = Dictionary(grouping: timeline, by: \.mediaID)
            var seen = Set<UUID>()
            let ids = timeline.map(\.mediaID).filter { seen.insert($0).inserted }
            var observations: [(reading: SpeakerReading, speaker: Int?)] = []
            var positions: [(id: UUID, start: Int, indices: [Int])] = []
            for (i, id) in ids.enumerated() {
                guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
                guard let entry = library.entry(id), let item = snapshot.mediaItem(id), let t = working[id] else {
                    throw TimelineTranscriber.Failure.noSound
                }
                let indices = Set((grouped[id] ?? []).map(\.index)).sorted()
                let job = Task.detached(priority: .userInitiated) {
                    try await Self.readSpeakers(entry, item: item, transcript: t, indices: indices) {
                        report(start + (1 - start) * (Double(i) + $0) / Double(ids.count))
                    }
                }
                progress.attach(job)
                let readings = try await withTaskCancellationHandler {
                    try await job.value
                } onCancel: { job.cancel() }
                let first = observations.count
                var measured: [Int] = []
                for index in indices {
                    guard let reading = readings[index] else { continue }
                    measured.append(index)
                    observations.append((reading, t.words[index].speaker))
                }
                positions.append((id, first, measured))
            }
            guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
            // Group immutable snapshots and edit each transcript once, away from the editor.
            let grouping = Task.detached(priority: .userInitiated) { [working, observations, positions] in
                try Task.checkCancellation()
                let observed = Set(observations.compactMap(\.speaker))
                let reserved = Self.reservedSpeakerIDs(in: working, observed: observed)
                let labels = SpeakerReading.labels(observations, reserved: reserved)
                try Task.checkCancellation()
                var hasSpeaker = timeline.contains { $0.speaker != nil }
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
                    if changed { changes[id] = file; hasSpeaker = true }
                }
                return (changes: changes, hasSpeaker: hasSpeaker)
            }
            progress.attach(grouping)
            let result = try await withTaskCancellationHandler {
                try await grouping.value
            } onCancel: { grouping.cancel() }
            guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
            guard project == snapshot, transcripts.all == original else {
                message = "The timeline or transcript changed. Try detecting speakers again."
                return false
            }
            if let notice = try Self.publishSpeakerDetection(result.changes, hasSpeaker: result.hasSpeaker,
                                                             timelineMedia: Set(ids),
                                                             inputs: Set(original.keys).union(missing), to: transcripts) {
                message = notice
                return false
            }
            return true
        } catch {
            if !progress.isCancelled && !Task.isCancelled { message = error.localizedDescription }
            return false
        }
    }

    /// A complete recognition pass can be useful even when no speaker was identifiable.
    /// Keep only newly heard timeline sources in that case. No labels means no automatic
    /// caption creation, so the editor can review the words and label them manually first.
    static func publishSpeakerDetection(_ changes: [UUID: Transcript], hasSpeaker: Bool,
                                        timelineMedia: Set<UUID>, inputs: Set<UUID>,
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
        if !updates.isEmpty { try store.saveDetected(updates) }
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
        for file in files.values {
            for (id, raw) in file.speakers.prefix(64).enumerated() {
                let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty, name != "Speaker \(id + 1)" { reserved.insert(id) }
            }
            // Measured, unnamed speakers can anchor a returning voice. Other assigned numbers stay taken.
            for word in file.words {
                if let id = word.speaker, !observed.contains(id) { reserved.insert(id) }
            }
        }
        return reserved
    }

    /// Decode bounded groups of adjacent words. Keep source times, including an audio track's start offset.
    private static func readSpeakers(_ entry: MediaLibrary.Loaded, item: MediaItem, transcript: Transcript,
                                     indices: [Int], report: (Double) -> Void) async throws -> [Int: SpeakerReading] {
        let voice = item.likelyVoiceStreams
        let streams = voice.isEmpty ? Array(entry.streams.indices) : voice
        let separate = streams.count > 1 && streams.allSatisfy { index in
            guard let stream = item.audioStream(index) else { return false }
            return SpeakerCapture.individualMic(channels: stream.channels, name: stream.name)
        }
        var result: [Int: SpeakerReading] = [:]
        let words = transcript.words
        let windows = SpeakerReadWindow.plan(words: words, indices: indices, length: entry.length)
        guard !windows.isEmpty else { report(1); return [:] }
        var sources: [(Int, AVAssetTrack, TimeRange)] = []
        for stream in streams {
            try Task.checkCancellation()
            guard let track = entry.audio(stream: stream) else { report(1); return [:] }
            let source = try await track.load(.timeRange)
            guard source.start.isNumeric, source.duration.isNumeric else { report(1); return [:] }
            sources.append((stream, track, TimeRange(start: Time(source.start), duration: Time(source.duration))))
        }
        for (number, window) in windows.enumerated() {
            try Task.checkCancellation()
            var captures: [Int: SpeakerCapture] = [:]
            for (stream, track, source) in sources {
                try Task.checkCancellation()
                let offset = max(window.range.start, source.start)
                let limit = min(window.range.end, source.end)
                guard offset < limit else { continue }
                let range = TimeRange(start: offset, end: limit)
                let pcm = try readMono(asset: entry.asset, track: track, range: range, alignToSource: true)
                for index in window.indices {
                    try Task.checkCancellation()
                    let word = words[index]
                    // Late starts and early ends can veto a word, never identify it.
                    let start = max(word.start, offset), end = min(word.end, limit)
                    guard start < end else { continue }
                    let a = Int(((start - offset).seconds * LoudnessAnalyzer.sampleRate).rounded())
                    let b = Int(((end - offset).seconds * LoudnessAnalyzer.sampleRate).rounded())
                    guard a < b, b <= pcm.count else { continue }
                    let complete = start == word.start && end == word.end
                    if sources.count == 1 {
                        if complete { result[index] = SpeakerReading.measure(pcm[a..<b]) }
                    } else {
                        captures[index, default: SpeakerCapture()].add(pcm[a..<b], stream: stream, complete: complete)
                    }
                }
            }
            for (index, capture) in captures {
                result[index] = capture.resolve(mediaID: item.id, microphoneCount: separate ? streams.count : nil)
            }
            report(Double(number + 1) / Double(windows.count))
        }
        return result
    }
}
