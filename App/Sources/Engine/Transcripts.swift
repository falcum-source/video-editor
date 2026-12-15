import AVFoundation
import Combine
import EditorCore
import Foundation

/// Keep the recognition route with the words in one atomic file. Older readers ignore
/// this optional key. A transcript without a recorded route keeps automatic selection.
private struct StoredTranscript: Codable {
    let value: Transcript
    let streams: [Int]?
    private enum Keys: String, CodingKey { case sourceAudioStreams }

    init(_ value: Transcript, streams: [Int]?) throws {
        if let streams, streams.isEmpty || streams.contains(where: { $0 < 0 }) || Set(streams).count != streams.count {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.value = value
        self.streams = streams?.sorted()
    }

    init(from decoder: Decoder) throws {
        let value = try Transcript(from: decoder)
        guard value.format <= Transcript.currentFormat else { throw CocoaError(.fileReadCorruptFile) }
        let container = try decoder.container(keyedBy: Keys.self)
        try self.init(value, streams: container.decodeIfPresent([Int].self, forKey: .sourceAudioStreams))
    }

    func encode(to encoder: Encoder) throws {
        try value.encode(to: encoder)
        var container = encoder.container(keyedBy: Keys.self)
        try container.encodeIfPresent(streams, forKey: .sourceAudioStreams)
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
}

/// The project's transcripts, one file per media item in the project's "Transcripts" folder (beside the project,
/// not in it: they are large and nothing in them is undone). Used from the main thread; observe it to redraw the
/// transcript when one arrives.
final class TranscriptStore: ObservableObject {
    let folder: URL
    /// By media id.
    @Published private(set) var all: [UUID: Transcript] = [:]

    private var routes: [UUID: [Int]] = [:]
    func sourceStreams(_ id: UUID) -> [Int]? { routes[id] }

    init(folder: URL) {
        self.folder = folder
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var found: [UUID: Transcript] = [:]
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file), let record = try? JSONDecoder().decode(StoredTranscript.self, from: data)
            else { continue }
            found[record.value.mediaID] = record.value
            routes[record.value.mediaID] = record.streams
        }
        all = found
    }

    func transcript(_ mediaID: UUID) -> Transcript? { all[mediaID] }

    private func file(_ mediaID: UUID) -> URL { folder.appendingPathComponent(mediaID.uuidString + ".json") }

    /// Keeps a transcript (replacing the one the file had).
    func save(_ transcript: Transcript, streams: [Int]? = nil) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let record = try StoredTranscript(transcript, streams: streams ?? routes[transcript.mediaID])
        let data = try record.encoded()
        _ = try checkedOriginal(transcript.mediaID)
        try data.write(to: file(transcript.mediaID), options: .atomic)
        routes[transcript.mediaID] = record.streams
        all[transcript.mediaID] = transcript
    }

    func checkCurrent(_ mediaIDs: Set<UUID>) throws {
        for id in mediaIDs { _ = try checkedOriginal(id) }
    }

    private struct StaleTranscript: LocalizedError {
        var errorDescription: String? {
            "A saved transcript changed or couldn’t be read. Reopen the project before editing the transcript again."
        }
    }

    // Each editor window has its own store. Only back up and replace the version this window analysed.
    private func checkedOriginal(_ id: UUID) throws -> Data? {
        let data: Data
        do {
            data = try Data(contentsOf: file(id))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile && all[id] == nil {
            return nil
        } catch { throw StaleTranscript() }
        guard let expected = all[id], let record = try? JSONDecoder().decode(StoredTranscript.self, from: data),
              record.value == expected, record.streams == routes[id] else { throw StaleTranscript() }
        return data
    }

    /// Stage the replacement files beside the originals. Publish the entire set only after every write succeeds.
    func saveDetected(_ changes: [UUID: Transcript], streams: [UUID: [Int]] = [:]) throws {
        guard !changes.isEmpty else { return }
        let fm = FileManager.default
        // Project archives skip hidden folders, including backups retained after a failed rollback.
        let staging = folder.appendingPathComponent(".speakers-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        var retainBackup = false
        defer { if !retainBackup { try? fm.removeItem(at: staging) } }
        for (id, value) in changes {
            let destination = file(id)
            if let original = try checkedOriginal(id) {
                try original.write(to: staging.appendingPathComponent(destination.lastPathComponent))
            }
            guard id == value.mediaID else { throw StaleTranscript() }
            let record = try StoredTranscript(value, streams: streams[id] ?? routes[id])
            try record.encoded().write(to: staging.appendingPathComponent(id.uuidString))
        }
        var installed: [UUID] = []
        do {
            for id in changes.keys {
                let destination = file(id)
                let replacement = staging.appendingPathComponent(id.uuidString)
                if all[id] != nil {
                    _ = try fm.replaceItemAt(destination, withItemAt: replacement)
                } else {
                    try fm.moveItem(at: replacement, to: destination)
                }
                installed.append(id)
            }
        } catch {
            for id in installed {
                let destination = file(id)
                let backup = staging.appendingPathComponent(destination.lastPathComponent)
                do {
                    if fm.fileExists(atPath: backup.path) {
                        _ = try fm.replaceItemAt(destination, withItemAt: backup)
                    } else {
                        try fm.removeItem(at: destination)
                    }
                } catch { retainBackup = true }
            }
            throw error
        }
        for id in changes.keys where streams[id] != nil { routes[id] = streams[id]?.sorted() }
        all.merge(changes) { _, detected in detected }
    }

    /// Relinking keeps a corrected transcript outside the active set and outside future archives.
    func archiveForRelink(_ id: UUID) throws {
        guard try checkedOriginal(id) != nil else { return }
        let backups = folder.deletingLastPathComponent().appendingPathComponent("Previous Transcripts")
        try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
        let backup = backups.appendingPathComponent("\(id.uuidString)-\(UUID().uuidString).json")
        try FileManager.default.moveItem(at: file(id), to: backup)
        routes[id] = nil
        all[id] = nil
    }

    func remove(_ mediaID: UUID) {
        try? FileManager.default.removeItem(at: file(mediaID))
        routes[mediaID] = nil
        all[mediaID] = nil
    }
}

/// Listens to one media file's sound with the same recogniser as the captions (`TimelineTranscriber`), giving its
/// words timed in the file's own time. The file is put alone in a composition, so nothing else on the timeline
/// (music, other voices) is heard, and its volume and effects don't matter. `streams`: which of the file's sound
/// tracks (AudioStreams.swift: a game recording's microphone, `MediaItem.likelyVoiceStreams`); nil, all of them.
enum MediaTranscriber {
    static func transcribe(_ entry: MediaLibrary.Loaded, locale: Locale, streams: [Int]? = nil, onDeviceOnly: Bool = false,
                           progress: @escaping (Double) -> Void) async throws -> [TranscribedWord] {
        try await listen(entry, locale: locale, streams: streams, onDeviceOnly: onDeviceOnly, progress: progress).words
    }

    static func listen(_ entry: MediaLibrary.Loaded, locale: Locale, streams: [Int]? = nil, onDeviceOnly: Bool,
                       watchPrivacy: Bool = false, progress: @escaping (Double) -> Void) async throws -> TimelineTranscriber.Outcome {
        let all = entry.streams
        let indices = streams ?? Array(all.indices)
        guard !indices.isEmpty, indices.allSatisfy(all.indices.contains), Set(indices).count == indices.count
        else { throw TimelineTranscriber.Failure.noSound }
        let tracks = indices.map { all[$0] }
        let composition = AVMutableComposition()
        var end = CMTime.zero
        for audio in tracks {
            var range = CMTimeRange(start: .zero, duration: entry.length.cm)
            if let own = try? await audio.load(.timeRange), own.duration.isNumeric, own.duration > .zero {
                range = CMTimeRangeGetIntersection(range, otherRange: own)
            }
            guard range.duration.isNumeric, range.duration > .zero else { continue }
            guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw TimelineTranscriber.Failure.mixdownFailed }
            // At the same time as in the file, so the words come back in the file's time.
            try track.insertTimeRange(range, of: audio, at: range.start)
            end = max(end, range.end)
        }
        guard end > .zero else { throw TimelineTranscriber.Failure.noSound }
        let range = CMTimeRange(start: .zero, end: end)
        let built = BuiltTimeline(composition: composition, videoComposition: AVMutableVideoComposition(),
                                  audioMix: AVMutableAudioMix(), duration: Time(range.end))
        let outcome = try await TimelineTranscriber.listen(built, locale: locale, onDeviceOnly: onDeviceOnly,
                                                           watchPrivacy: watchPrivacy, progress: progress)
        if let failure = TimelineTranscriber.explain(outcome) { throw failure }
        return outcome
    }
}
