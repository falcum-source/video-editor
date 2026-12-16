import AVFoundation
import Combine
import EditorCore
import Foundation

/// Keep the recognition route with the words in one atomic file. Older readers ignore
/// this optional key. A transcript without a recorded route keeps automatic selection.
struct StoredTranscript: Codable {
    let value: Transcript
    let streams: [Int]?
    let confirmed: Bool
    private enum Keys: String, CodingKey { case sourceAudioStreams, microphoneChoiceConfirmed }

    init(_ value: Transcript, streams: [Int]?, confirmed: Bool) throws {
        if let streams, streams.isEmpty || streams.contains(where: { $0 < 0 }) || Set(streams).count != streams.count {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.value = value
        self.streams = streams?.sorted()
        self.confirmed = confirmed && streams != nil
    }

    init(from decoder: Decoder) throws {
        let value = try Transcript(from: decoder)
        guard value.format <= Transcript.currentFormat else { throw CocoaError(.fileReadCorruptFile) }
        let container = try decoder.container(keyedBy: Keys.self)
        try self.init(value, streams: container.decodeIfPresent([Int].self, forKey: .sourceAudioStreams),
                      confirmed: container.decodeIfPresent(Bool.self, forKey: .microphoneChoiceConfirmed) ?? false)
    }

    func encode(to encoder: Encoder) throws {
        try value.encode(to: encoder)
        var container = encoder.container(keyedBy: Keys.self)
        try container.encodeIfPresent(streams, forKey: .sourceAudioStreams)
        if confirmed { try container.encode(true, forKey: .microphoneChoiceConfirmed) }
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
    // Automatic recognition may listen to the entire mix. Only an explicit user choice
    // can override the normal voice-only rule when applying an audio replacement.
    private var confirmed: Set<UUID> = []
    var confirmedMicrophones: [UUID: [Int]] { routes.filter { confirmed.contains($0.key) } }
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
            if record.confirmed { confirmed.insert(record.value.mediaID) }
        }
        all = found
    }

    func transcript(_ mediaID: UUID) -> Transcript? { all[mediaID] }

    private func file(_ mediaID: UUID) -> URL { folder.appendingPathComponent(mediaID.uuidString + ".json") }

    /// Keeps a transcript (replacing the one the file had).
    func save(_ transcript: Transcript, streams: [Int]? = nil) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let route = streams?.sorted() ?? routes[transcript.mediaID]
        let keep = confirmed.contains(transcript.mediaID) && route == routes[transcript.mediaID]
        let record = try StoredTranscript(transcript, streams: route, confirmed: keep)
        let data = try record.encoded()
        _ = try checkedOriginal(transcript.mediaID)
        try data.write(to: file(transcript.mediaID), options: .atomic)
        routes[transcript.mediaID] = record.streams
        if !keep { confirmed.remove(transcript.mediaID) }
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
              record.value == expected, record.streams == routes[id], record.confirmed == confirmed.contains(id) else { throw StaleTranscript() }
        return data
    }

    /// Both URLs are in the same project folder. rename atomically installs an already
    /// written file. A failed operation leaves the previous transcript in place.
    private func replace(_ destination: URL, with staged: URL) throws {
        let result = staged.withUnsafeFileSystemRepresentation { from in
            destination.withUnsafeFileSystemRepresentation { to -> Int32 in
                guard let from, let to else { return EINVAL }
                return rename(from, to) == 0 ? 0 : errno
            }
        }
        if result != 0 { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
    }

    /// Stage the replacement files beside the originals. Publish the entire set only after every write succeeds.
    func saveDetected(_ changes: [UUID: Transcript], streams: [UUID: [Int]] = [:],
                      chosen: Set<UUID> = []) throws {
        guard !changes.isEmpty else { return }
        let fm = FileManager.default
        // Project archives skip hidden folders, including backups retained after a failed rollback.
        let staging = folder.appendingPathComponent(".speakers-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        var retainBackup = false
        defer { if !retainBackup { try? fm.removeItem(at: staging) } }
        var next = confirmed
        for (id, value) in changes {
            let destination = file(id)
            if let original = try checkedOriginal(id) {
                try original.write(to: staging.appendingPathComponent(destination.lastPathComponent))
            }
            guard id == value.mediaID else { throw StaleTranscript() }
            if let route = streams[id] {
                if chosen.contains(id) { next.insert(id) }
                else if route.sorted() != routes[id] { next.remove(id) }
            }
            let record = try StoredTranscript(value, streams: streams[id] ?? routes[id], confirmed: next.contains(id))
            try record.encoded().write(to: staging.appendingPathComponent(id.uuidString))
        }
        var installed: [UUID] = []
        do {
            for id in changes.keys {
                let destination = file(id)
                let replacement = staging.appendingPathComponent(id.uuidString)
                if all[id] != nil {
                    try replace(destination, with: replacement)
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
                        try replace(destination, with: backup)
                    } else {
                        try fm.removeItem(at: destination)
                    }
                } catch { retainBackup = true }
            }
            throw error
        }
        for id in changes.keys where streams[id] != nil { routes[id] = streams[id]?.sorted() }
        confirmed = next
        all.merge(changes) { _, detected in detected }
    }

    // Relink keeps the media ID but gives each copied file a unique name. Remember
    // only this window’s backups for as long as its undo history can revisit them.
    private var previous: [UUID: [String: URL]] = [:]

    func followRelinkHistory(from before: Project, to after: Project) throws {
        guard !previous.isEmpty, before.media != after.media else { return }
        var names: [UUID: String] = [:]
        for item in before.media where previous[item.id] != nil { names[item.id] = item.fileName }
        var change: (id: UUID, from: String, to: String)?
        for item in after.media {
            guard let from = names[item.id], from != item.fileName else { continue }
            // Relink commits a single file at a time. Never partially swap a batch.
            guard change == nil else { throw StaleTranscript() }
            change = (item.id, from, item.fileName)
        }
        if let change { try archiveForRelink(change.id, from: change.from, restoring: change.to) }
    }

    /// Keep inactive transcripts outside project archives. An accepted relink is
    /// one history step per file. Check both sides before switching the active file.
    func archiveForRelink(_ id: UUID, from source: String? = nil, restoring target: String? = nil) throws {
        let active = file(id)
        let original = try checkedOriginal(id)
        let restore = target.flatMap { previous[id]?[$0] }
        let next = try restore.map { try JSONDecoder().decode(StoredTranscript.self, from: Data(contentsOf: $0)) }
        if let next, next.value.mediaID != id { throw StaleTranscript() }

        let fm = FileManager.default
        let backups = folder.deletingLastPathComponent().appendingPathComponent("Previous Transcripts")
        let backup = backups.appendingPathComponent("\(id.uuidString)-\(UUID().uuidString).json")
        if let original {
            try fm.createDirectory(at: backups, withIntermediateDirectories: true)
            if let restore {
                // Leave the active file in place until the atomic swap succeeds.
                try original.write(to: backup, options: .atomic)
                try replace(active, with: restore)
            } else {
                try fm.moveItem(at: active, to: backup)
            }
        } else if let restore {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try fm.moveItem(at: restore, to: active)
        }

        if let source {
            // Track even an empty original. A transcript may arrive after relinking.
            var versions = previous[id] ?? [:]
            versions[source] = original == nil ? nil : backup
            if let target { versions[target] = nil }
            previous[id] = versions
        }
        if next?.confirmed == true { confirmed.insert(id) } else { confirmed.remove(id) }
        routes[id] = next?.streams
        all[id] = next?.value
    }

    func remove(_ mediaID: UUID) {
        try? FileManager.default.removeItem(at: file(mediaID))
        confirmed.remove(mediaID)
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
