import AVFoundation
import EditorCore
import Foundation

extension GameDialogueSpeech {
    /// Called in a cancellable worker. Read to the first sound, even when it
    /// occurs late. A silent recording returns [] and needs no speech pass.
    static func activeStreams(_ entry: MediaLibrary.Loaded, item: MediaItem,
                              preferred: [Int], progress: (Double) -> Void = { _ in }) async throws -> [Int] {
        try await entry.requireCurrentSpeechSource()
        let count = entry.streams.count
        guard entry.matchesCensorTracks(of: item), count == item.audioStreamCount,
              !preferred.isEmpty, preferred.allSatisfy(entry.streams.indices.contains) else {
            throw SpeakerMicrophones.Failure.changed
        }
        var scanned = 0
        let names = (0..<count).map { item.audioStream($0)?.name }
        let selected = try selection(count: count, preferred: preferred, names: names) { index in
            try Task.checkCancellation()
            guard let track = entry.audio(stream: index) else { throw SpeakerMicrophones.Failure.changed }
            defer {
                scanned += 1
                progress(Double(scanned) / Double(count))
            }
            return try audible(entry, track: track) { progress((Double(scanned) + $0) / Double(count)) }
        }
        try await entry.requireCurrentSpeechSource()
        return selected
    }

    /// One reader per track. Keep only one packet plus a partial frame of
    /// energy. Never restart decoding or treat a read failure as silence.
    private static func audible(_ entry: MediaLibrary.Loaded, track: AVAssetTrack,
                                progress: (Double) -> Void) throws -> Bool {
        let reader = try AVAssetReader(asset: entry.asset)
        let rate = TimelineTranscriber.listenRate
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVNumberOfChannelsKey: 1,
            AVSampleRateKey: rate, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        output.alwaysCopiesSampleData = false
        reader.timeRange = TimeRange(start: .zero, duration: entry.length).cm
        guard reader.canAdd(output) else { throw TimelineTranscriber.Failure.mixdownFailed }
        reader.add(output)
        guard reader.startReading() else { throw TimelineTranscriber.Failure.mixdownFailed }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var activity = Activity(sampleRate: rate)
        var samples: [Float] = []
        var last = 0.0
        while let buffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard CMSampleBufferGetNumSamples(buffer) > 0 else { continue }
            guard SampleBufferPCM.floats(buffer, into: &samples),
                  samples.count == CMSampleBufferGetNumSamples(buffer) else {
                throw TimelineTranscriber.Failure.mixdownFailed
            }
            if activity.add(samples) { return true }
            let time = CMSampleBufferGetPresentationTimeStamp(buffer)
            if time.isNumeric, entry.length > .zero {
                let fraction = min(1, time.seconds / entry.length.seconds)
                if fraction - last >= 0.01 {
                    progress(fraction)
                    last = fraction
                }
            }
        }
        try Task.checkCancellation()
        guard reader.status == .completed else { throw TimelineTranscriber.Failure.mixdownFailed }
        return activity.audibleTail
    }
}
