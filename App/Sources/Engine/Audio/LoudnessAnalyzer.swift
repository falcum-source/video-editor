import AVFoundation
import EditorCore
import Foundation

/// Measures a built timeline's loudness (EBU R128) by reading its mixed sound the way export does: an
/// AVAssetReaderAudioMixOutput with the timeline's audio mix (volume ramps, effect taps, mixer), as 48 kHz stereo
/// floats, into the core's `LoudnessMeter`. Runs on whatever thread calls it (never the main one: it reads the
/// whole stretch, which takes a while for a long timeline).
enum LoudnessAnalyzer {
    static let sampleRate = 48_000.0

    enum Failure: Error { case reading(Error?) }

    /// The built timeline must be made for this measurement alone: its effect taps hold the state of the sound
    /// going through them. `progress` gets 0…1 now and then; `isCancelled` is asked as it goes (then it throws
    /// `CancellationError`).
    static func measure(_ built: BuiltTimeline, range: TimeRange, progress: (Double) -> Void,
                        isCancelled: () -> Bool) throws -> LoudnessReport {
        let tracks = built.composition.tracks(withMediaType: .audio)
        guard !tracks.isEmpty, range.duration > .zero else { return .silent }
        let reader = try AVAssetReader(asset: built.composition)
        reader.timeRange = range.cm
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.audioMix = built.audioMix
        output.audioTimePitchAlgorithm = .spectral
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.reading(nil) }
        reader.add(output)
        guard reader.startReading() else { throw Failure.reading(reader.error) }

        let meter = LoudnessMeter(sampleRate: sampleRate, channels: 2)
        var samples: [Float] = []
        let total = range.duration.seconds
        var lastReport = 0.0
        while let buffer = output.copyNextSampleBuffer() {
            if isCancelled() {
                reader.cancelReading()
                throw CancellationError()
            }
            let frames = CMSampleBufferGetNumSamples(buffer)
            if frames == 0 { continue }
            // A missing packet would base the gain on only part of the mix.
            guard SampleBufferPCM.floats(buffer, into: &samples), samples.count.isMultiple(of: 2),
                  samples.count / 2 == frames else {
                reader.cancelReading()
                throw Failure.reading(CocoaError(.fileReadCorruptFile))
            }
            samples.withUnsafeBufferPointer { meter.process(interleaved: $0.baseAddress!, frames: $0.count / 2) }
            let done = Double(meter.frames) / sampleRate / max(total, 0.001)
            if done - lastReport >= 0.01 {
                lastReport = done
                progress(min(done, 1))
            }
        }
        if isCancelled() { throw CancellationError() }
        guard reader.status == .completed else { throw Failure.reading(reader.error) }
        progress(1)
        return meter.report
    }
}

/// Getting 32-bit float interleaved samples out of a sample buffer, and making one.
enum SampleBufferPCM {
    /// The buffer's samples as floats (interleaved). False when it isn't 32-bit float PCM or can't be read.
    static func floats(_ buffer: CMSampleBuffer, into out: inout [Float]) -> Bool {
        guard let format = CMSampleBufferGetFormatDescription(buffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mBitsPerChannel == 32, let block = CMSampleBufferGetDataBuffer(buffer) else { return false }
        let length = CMBlockBufferGetDataLength(block)
        let count = length / MemoryLayout<Float>.size
        guard count > 0 else { return false }
        if out.count != count { out = [Float](repeating: 0, count: count) }
        let status = out.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size,
                                       destination: bytes.baseAddress!)
        }
        return status == kCMBlockBufferNoErr
    }
}
