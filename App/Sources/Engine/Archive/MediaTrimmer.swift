import AVFoundation
import EditorCore
import Foundation

/// Copies a stretch of a video or sound file without decoding it (AVAssetExportSession's passthrough), for trimmed
/// archives. The new file starts at the stretch's start, so the project's clips move back by it
/// (`Project.trimmingMedia`).
enum MediaTrimmer {
    /// The copy and how long it really plays. nil when passthrough can't make it, or when the copy doesn't hold
    /// everything up to `mustReach` (the end of the last use, in the copy's time); the caller then keeps the whole
    /// file.
    /// `audioTracks`: how many sound tracks the copy must keep (a game recording's microphone and voice chat
    /// too, AudioStreams.swift); one that keeps fewer isn't used.
    static func trim(_ source: URL, kind: MediaKind, range: TimeRange, mustReach: Time, into folder: URL,
                     baseName: String, audioTracks: Int = 0) async -> (url: URL, duration: Time)? {
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            return nil
        }
        // A .mov holds any codec a phone records; a sound file keeps its own kind where it can.
        let wanted: [AVFileType] = kind == .audio ? [.m4a, .mov, .caf] : [.mov, .mp4]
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
        session.outputURL = url
        session.outputFileType = type
        session.timeRange = range.cm
        session.shouldOptimizeForNetworkUse = false
        await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                session.exportAsynchronously { done.resume() }
            }
        } onCancel: {
            session.cancelExport()
        }
        guard session.status == .completed else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        let copy = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let length = try? await copy.load(.duration), length.isNumeric, Time(length) >= mustReach else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        if audioTracks > 1 {
            let kept = (try? await copy.loadTracks(withMediaType: .audio).count) ?? 0
            guard kept >= audioTracks else {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
        }
        return (url, min(Time(length), range.duration))
    }
}
