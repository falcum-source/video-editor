import AVFoundation
import EditorCore
import Foundation

/// A passthrough copy for the archive and XML/EDL exporters. nil keeps the original with a
/// warning. A changed or unverifiable audio route must never be packaged as a successful trim.
enum MediaTrimmer {
    // AVAssetExportSession is not Sendable. Only expose starting and cancelling
    // to the handler, and serialize them so a pre-start cancellation cannot be lost.
    private final class Passthrough: @unchecked Sendable {
        private let session: AVAssetExportSession
        private let lock = NSLock()
        private var started = false

        init(_ session: AVAssetExportSession) { self.session = session }

        func run() async throws {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    lock.withLock {
                        guard !Task.isCancelled else { done.resume(); return }
                        started = true
                        session.exportAsynchronously { done.resume() }
                    }
                }
            } onCancel: {
                if self.lock.withLock({ self.started }) { self.session.cancelExport() }
            }
            try Task.checkCancellation()
        }
    }

    struct StreamMismatch: LocalizedError {
        let name: String
        var errorDescription: String? {
            "Couldn’t verify the audio tracks for “\(name)” after trimming. Check the source or export with all media."
        }
    }

    static func trim(_ source: URL, item: MediaItem, range: TimeRange, mustReach: Time, into folder: URL,
                     baseName: String) async throws -> (url: URL, duration: Time, streams: [MediaAudioStream])? {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            return nil
        }
        // Even projects predating stream metadata may have more than one microphone.
        let original = try await streams(of: asset, item: item)
        try verifySource(item: item, original: original)

        // Prefer QuickTime for multitrack sound. An audio-only M4A can omit alternate tracks.
        let wanted: [AVFileType] = item.kind == .audio && original.count <= 1 ? [.m4a, .mov, .caf] : [.mov, .mp4]
        guard let type = wanted.first(where: { session.supportedFileTypes.contains($0) }) else { return nil }
        let ext: String
        switch type {
        case .m4a: ext = "m4a"
        case .caf: ext = "caf"
        case .mp4: ext = "mp4"
        default: ext = "mov"
        }
        let url = folder.appendingPathComponent(baseName + "." + ext, isDirectory: false)
        try? FileManager.default.removeItem(at: url)
        var keep = false
        defer { if !keep { try? FileManager.default.removeItem(at: url) } }
        session.outputURL = url
        session.outputFileType = type
        session.timeRange = range.cm
        session.shouldOptimizeForNetworkUse = false
        try await Passthrough(session).run()
        if (session.error as? AVError)?.code == .diskFull {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        guard session.status == .completed else { return nil }
        let copy = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let copied = try await streams(of: copy, item: item)
        let verified = try verifiedStreams(item: item, original: original, copied: copied)
        let length = try? await copy.load(.duration)
        try Task.checkCancellation()
        guard let length, length.isNumeric, Time(length) >= mustReach else { return nil }
        keep = true
        return (url, min(Time(length), range.duration), verified)
    }

    private static func streams(of asset: AVURLAsset, item: MediaItem) async throws -> [MediaAudioStream] {
        let tracks = try? await asset.loadTracks(withMediaType: .audio)
        try Task.checkCancellation()
        guard let tracks else { throw StreamMismatch(name: item.name) }
        let streams = await MediaLibrary.audioStreams(of: tracks)
        try Task.checkCancellation()
        return streams
    }

    static func verifySource(item: MediaItem, original: [MediaAudioStream]) throws {
        let expected = item.audioStreams ?? []
        guard original.count >= item.audioStreamCount,
              expected.isEmpty || expected.count == original.count,
              expected.allSatisfy({ saved in
                  original.indices.contains(saved.index) &&
                  (saved.trackID == 0 || original[saved.index].trackID == saved.trackID)
              }) else { throw StreamMismatch(name: item.name) }
    }

    /// Clip and transcript routes are positional. Keep the file's actual IDs and reject
    /// ambiguous renumbering instead of mistaking the second microphone for the first.
    static func verifiedStreams(item: MediaItem, original: [MediaAudioStream],
                                copied: [MediaAudioStream]) throws -> [MediaAudioStream] {
        let mismatch = StreamMismatch(name: item.name)
        guard copied.count == original.count, Set(copied.map(\.trackID)).count == copied.count else { throw mismatch }
        var result = copied
        for index in original.indices {
            let before = original[index], after = copied[index]
            guard before.index == index, after.index == index, after.trackID != 0,
                  before.channels == 0 || before.channels == after.channels else { throw mismatch }
            if original.count > 1, let name = before.name, let copyName = after.name,
               name != copyName, original.contains(where: { $0.name == copyName }) {
                throw mismatch
            }
            if original.count > 1 && before.trackID != after.trackID {
                // A renumbered track is safe only if its embedded name identifies it uniquely in both files.
                guard !original.contains(where: { $0.trackID == after.trackID }),
                      let name = before.name, !name.isEmpty, name == after.name,
                      original.filter({ $0.name == name }).count == 1,
                      copied.filter({ $0.name == name }).count == 1 else { throw mismatch }
            }
            let saved = item.audioStream(index)
            result[index].name = saved?.name ?? before.name ?? after.name
            result[index].language = saved?.language ?? before.language ?? after.language
        }
        return result
    }

    static func updateStreams(_ streams: [UUID: [MediaAudioStream]], in project: inout Project) {
        for index in project.media.indices {
            guard let actual = streams[project.media[index].id] else { continue }
            let duration = project.media[index].duration
            project.media[index].audioStreams = actual.map { stream in
                var cut = stream
                cut.duration = min(duration, stream.duration)
                return cut
            }
            project.media[index].hasAudio = !actual.isEmpty
        }
    }
}
