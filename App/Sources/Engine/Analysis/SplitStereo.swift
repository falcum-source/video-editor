import AVFoundation
import EditorCore
import Foundation

/// One bounded speaker-analysis window. The two side numbers exist only while
/// grouping this recording. Recognition and transcript provenance use the AV track.
struct SplitStereo {
    private var left: [Float]
    private var right: [Float]
    private var decoded = IndexSet()

    init(frames: Int) {
        left = [Float](repeating: 0, count: frames)
        right = [Float](repeating: 0, count: frames)
    }

    static func stream(_ item: MediaItem, streams: Set<Int>, trackIDs: [Int]) -> Int? {
        guard streams.count == 1, let index = streams.first,
              trackIDs.indices.contains(index), index < item.audioStreamCount,
              let metadata = item.audioStream(index), metadata.channels == 2,
              metadata.trackID != 0, metadata.trackID == trackIDs[index] else { return nil }
        return index
    }

    mutating func place(_ block: [Float], at offset: Int) throws {
        guard block.count.isMultiple(of: 2) else { throw SpeakerMicrophones.Failure.changed }
        let frames = block.count / 2
        guard offset < left.count, offset > -frames else { return }
        let start = max(0, offset), skip = max(0, -offset)
        let count = min(left.count - start, frames - skip)
        for i in 0..<count {
            left[start + i] = block[2 * (skip + i)]
            right[start + i] = block[2 * (skip + i) + 1]
        }
        decoded.insert(integersIn: start..<(start + count))
    }

    func reading(_ range: Range<Int>, mediaID: UUID) -> SpeakerReading? {
        guard !range.isEmpty, decoded.contains(integersIn: range) else { return nil }
        var capture = SpeakerCapture()
        capture.add(left[range], stream: 0, complete: true)
        capture.add(right[range], stream: 1, complete: true)
        guard var reading = capture.resolve(mediaID: mediaID, microphoneCount: 2) else { return nil }
        // One active side alone must never seed pitch groups in dual-mic mode.
        reading.requiresIndependentMic = true
        return reading
    }
}

extension SplitStereo {
    /// The reader can upmix mono to stereo. Verify the encoded source before
    /// requesting stereo, then check the actual output layout on every buffer.
    static func verify(_ track: AVAssetTrack, expectedID: Int) async throws {
        guard expectedID != 0, Int(track.trackID) == expectedID else { throw SpeakerMicrophones.Failure.changed }
        let formats = try await track.load(.formatDescriptions)
        guard !formats.isEmpty, formats.allSatisfy({
            CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mChannelsPerFrame == 2
        }) else { throw SpeakerMicrophones.Failure.changed }
    }

    static func read(asset: AVAsset, track: AVAssetTrack, range: TimeRange) throws -> Self {
        let rate = LoudnessAnalyzer.sampleRate
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range.cm
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw LoudnessAnalyzer.Failure.reading(nil) }
        reader.add(output)
        guard reader.startReading() else { throw LoudnessAnalyzer.Failure.reading(reader.error) }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var window = Self(frames: Int((range.duration.seconds * rate).rounded(.up)))
        var block: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            BackgroundWork.shared.waitWhilePaused()
            try Task.checkCancellation()
            let frames = CMSampleBufferGetNumSamples(buffer)
            guard frames > 0 else { continue }
            let stamp = CMSampleBufferGetPresentationTimeStamp(buffer)
            guard stamp.isNumeric, let format = CMSampleBufferGetFormatDescription(buffer),
                  let pcm = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  pcm.mChannelsPerFrame == 2, pcm.mBytesPerFrame == 8, pcm.mSampleRate == rate,
                  pcm.mFormatFlags & (kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsBigEndian) == 0,
                  SampleBufferPCM.floats(buffer, into: &block), block.count == frames * 2,
                  let offset = Int(exactly: ((Time(stamp) - range.start).seconds * rate).rounded())
            else { throw LoudnessAnalyzer.Failure.reading(nil) }
            try window.place(block, at: offset)
        }
        guard reader.status == .completed else { throw LoudnessAnalyzer.Failure.reading(reader.error) }
        return window
    }
}
