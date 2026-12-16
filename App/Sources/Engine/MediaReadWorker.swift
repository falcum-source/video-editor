import AVFoundation
import EditorCore
import os

/// A utility queue per job. The encoders wait on writer callbacks, so keep that blocking wait
/// off both the main thread and Swift's cooperative thread pool. Only AVURLAsset (Sendable)
/// and persistent track IDs cross into the worker. Resolve the tracks on the worker itself.
actor MediaReadWorker {
    private let queue = DispatchSerialQueue(label: "editor.media.read", qos: .utility)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    func signal(_ asset: AVURLAsset, id: CMPersistentTrackID, length: Time, mix: AnalysisMix, cancel: AnalysisCancelFlag,
                progress: @Sendable (Double) -> Void) async -> AnalysisSignal? {
        guard !cancel.isCancelled, let track = try? await asset.loadTrack(withTrackID: id),
              track.mediaType == .audio else { return nil }
        return AnalysisAudioReader.read(asset, track: track, length: length, mix: mix, cancel: cancel, progress: progress)
    }

    func timing(_ asset: AVURLAsset, id: CMPersistentTrackID) async -> FrameRate? {
        guard let track = try? await asset.loadTrack(withTrackID: id), track.mediaType == .video,
              let times = MediaOptimizer.frameTimes(asset: asset, track: track, limit: MediaOptimizer.sampledFrames),
              let report = FrameTiming.analyze(times), report.isVariable else { return nil }
        return report.suggestedRate
    }

    func proxy(_ asset: AVURLAsset, id: CMPersistentTrackID, traits: VideoTraits, to url: URL,
               flag: JobFlag, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard !flag.isCancelled, let track = try await asset.loadTrack(withTrackID: id),
              track.mediaType == .video else { throw ProxyFailure.cantRead }
        let (transform, range, formats, scale) = try await track.load(.preferredTransform, .timeRange, .formatDescriptions, .naturalTimeScale)
        guard !flag.isCancelled else { throw ProxyFailure.cancelled }
        let hdrColor = ProxyMaker.hdrColorProperties(format: formats.first, transfer: traits.transfer)
        try ProxyMaker.make(asset: asset, track: track, transform: transform, range: range, scale: scale,
                            traits: traits, longSide: ProxyPolicy.longSide, hdrColor: hdrColor, to: url, flag: flag, progress: progress)
    }

    func optimize(_ asset: AVURLAsset, id: CMPersistentTrackID, audioIDs: [CMPersistentTrackID],
                  names: [String], traits: VideoTraits, audioEnd: Time, rate: FrameRate, to url: URL,
                  flag: JobFlag, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard !flag.isCancelled, let video = try await asset.loadTrack(withTrackID: id),
              video.mediaType == .video else { throw ProxyFailure.cantRead }
        let (transform, range, formats) = try await video.load(.preferredTransform, .timeRange, .formatDescriptions)
        var audio: [(track: AVAssetTrack, format: CMFormatDescription?)] = []
        for audioID in audioIDs {
            guard !flag.isCancelled, let track = try await asset.loadTrack(withTrackID: audioID),
                  track.mediaType == .audio else { throw ProxyFailure.cantRead }
            audio.append((track, (try? await track.load(.formatDescriptions))?.first))
        }
        guard !flag.isCancelled else { throw ProxyFailure.cancelled }
        try MediaOptimizer.makeConstantRate(asset: asset, video: video, videoFormat: formats.first,
                                             audio: audio, trackNames: names, traits: traits, transform: transform,
                                             range: range, audioEnd: audioEnd, rate: rate, to: url, flag: flag,
                                             progress: progress)
    }
}

/// A worker may submit numbers, but only the main actor can access the owning
/// model or decide whether a job is still current. Drop repeated fractions
/// before they reach the main queue, even on long 120 fps recordings.
@MainActor
final class MediaReadProgress {
    private let show: (Double) -> Void
    private let shown = OSAllocatedUnfairLock(initialState: 0.0)

    private init(_ show: @escaping (Double) -> Void) { self.show = show }

    static func reporter(_ show: @escaping (Double) -> Void) -> @Sendable (Double) -> Void {
        let relay = MediaReadProgress(show)
        return { relay.post($0) }
    }

    nonisolated private func post(_ fraction: Double) {
        guard shown.withLock({ previous in
            guard fraction > previous, fraction - previous >= 0.01 || fraction >= 1 else { return false }
            previous = fraction
            return true
        }) else { return }
        DispatchQueue.main.async { self.show(fraction) }
    }
}
