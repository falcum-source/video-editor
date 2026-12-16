import AVFoundation
import EditorCore
import Foundation

extension GameDialogueSpeech {
    /// Called in a cancellable worker. Stop at the first audible block, but
    /// don't declare silence from the introduction or a sparse probe. Decode
    /// bounded windows instead of allocating the full recording.
    static func activeStreams(_ entry: MediaLibrary.Loaded, item: MediaItem,
                              preferred: [Int], progress: (Double) -> Void = { _ in }) async throws -> [Int] {
        try await entry.requireCurrentSpeechSource()
        let count = entry.streams.count
        guard entry.matchesCensorTracks(of: item), count == item.audioStreamCount,
              !preferred.isEmpty, preferred.allSatisfy(entry.streams.indices.contains) else {
            throw SpeakerMicrophones.Failure.changed
        }
        var scanned = 0
        let selected = try selection(count: count, preferred: preferred) { index in
            guard let track = entry.audio(stream: index) else { throw SpeakerMicrophones.Failure.changed }
            defer {
                scanned += 1
                progress(Double(scanned) / Double(count))
            }
            var start = Time.zero
            while start < entry.length {
                try Task.checkCancellation()
                let range = TimeRange(start: start, duration: min(entry.length - start, Time(seconds: 12)))
                let samples = try EditorModel.readMono(asset: entry.asset, track: track, range: range)
                if audible(samples, sampleRate: LoudnessAnalyzer.sampleRate) { return true }
                start = range.end
                progress((Double(scanned) + start.seconds / entry.length.seconds) / Double(count))
            }
            return false
        }
        try await entry.requireCurrentSpeechSource()
        return selected
    }
}
