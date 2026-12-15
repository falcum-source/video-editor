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
        await open()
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
                    let heard = try await job.value
                    working[id] = Transcript(mediaID: id, locale: locale.identifier, heard: heard)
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
            var positions: [(UUID, Int)] = []
            var reserved = Set<Int>()
            for t in working.values {
                for (id, name) in t.speakers.enumerated() where name != "Speaker \(id + 1)" { reserved.insert(id) }
            }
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
                let readings = try await job.value
                for index in indices {
                    guard let reading = readings[index] else { continue }
                    positions.append((id, index))
                    observations.append((reading, t.words[index].speaker))
                }
            }
            // Avoid reusing a labelled number from an off-timeline file or an unmeasurable word.
            let observed = Set(observations.compactMap(\.speaker))
            for t in working.values { reserved.formUnion(t.words.compactMap(\.speaker).filter { !observed.contains($0) }) }
            let labels = SpeakerReading.labels(observations, reserved: reserved)
            for (i, position) in positions.enumerated() {
                guard let label = labels[i], observations[i].speaker == nil else { continue }
                let (id, index) = position
                working[id]?.words[index].speaker = label
                while let count = working[id]?.speakers.count, count <= label {
                    working[id]?.speakers.append("Speaker \(count + 1)")
                }
            }
            guard !progress.isCancelled, !Task.isCancelled, !isGone else { return false }
            guard project == snapshot, transcripts.all == original else {
                message = "The timeline or transcript changed. Try detecting speakers again."
                return false
            }
            guard timeline.contains(where: { working[$0.mediaID]?.words[$0.index].speaker != nil }) else {
                message = "Couldn’t distinguish voices reliably. Assign speakers in Transcript or use Timeline audio."
                return false
            }
            try transcripts.saveDetected(working.filter { original[$0.key] != $0.value })
            return true
        } catch {
            if !progress.isCancelled && !Task.isCancelled { message = error.localizedDescription }
            return false
        }
    }

    /// Decode bounded groups of adjacent words. Keep source times, including an audio track's start offset.
    private static func readSpeakers(_ entry: MediaLibrary.Loaded, item: MediaItem, transcript: Transcript,
                                     indices: [Int], report: (Double) -> Void) async throws -> [Int: SpeakerReading] {
        let voice = item.likelyVoiceStreams
        let tracks = voice.isEmpty ? entry.streams : voice.compactMap { entry.audio(stream: $0) }
        var result: [Int: SpeakerReading] = [:]
        let words = transcript.words
        let windows = SpeakerReadWindow.plan(words: words, indices: indices, length: entry.length)
        guard !windows.isEmpty else { report(1); return [:] }
        var sources: [(AVAssetTrack, TimeRange)] = []
        for track in tracks {
            try Task.checkCancellation()
            let source = try await track.load(.timeRange)
            guard source.start.isNumeric, source.duration.isNumeric else { continue }
            sources.append((track, TimeRange(start: Time(source.start), duration: Time(source.duration))))
        }
        for (number, window) in windows.enumerated() {
            try Task.checkCancellation()
            var readings: [Int: [SpeakerReading]] = [:]
            for (track, source) in sources {
                try Task.checkCancellation()
                let offset = max(window.range.start, source.start)
                let limit = min(window.range.end, source.end)
                guard offset < limit else { continue }
                let range = TimeRange(start: offset, end: limit)
                let pcm = try readMono(asset: entry.asset, track: track, range: range, alignToSource: true)
                for index in window.indices {
                    try Task.checkCancellation()
                    let word = words[index]
                    guard word.start >= offset, word.end <= limit else { continue }
                    let a = Int((word.start - offset).seconds * LoudnessAnalyzer.sampleRate)
                    let b = Int((word.end - offset).seconds * LoudnessAnalyzer.sampleRate)
                    if a < b, b <= pcm.count, let reading = SpeakerReading.measure(pcm[a..<b]) {
                        readings[index, default: []].append(reading)
                    }
                }
            }
            for (index, options) in readings { result[index] = SpeakerReading.dominant(options) }
            report(Double(number + 1) / Double(windows.count))
        }
        return result
    }
}
